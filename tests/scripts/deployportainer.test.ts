import { expect, test } from "bun:test";
import { chmod, copyFile, mkdir, mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parse } from "yaml";

const repo = join(import.meta.dir, "../..");
const stack = { Id: 127, EndpointId: 1, Name: "agents", Type: 1 };
const savedEnv = [
  { name: "PUBLIC_URL", value: "https://agents.example.com" },
  { name: "CORS_ORIGIN", value: "https://console.example.com" },
  { name: "JWT_SECRET", value: "portainer-jwt" },
  { name: "ENCRYPTION_KEY", value: "portainer-encryption-key" },
  { name: "POSTGRES_USER", value: "postgres" },
  { name: "POSTGRES_PASSWORD", value: "portainer-db-password" },
  { name: "EXTRA_OPTION", value: "" },
];
const localEnv = [
  "PUBLIC_URL=https://agents.example.com",
  "JWT_SECRET=local-jwt",
  "ENCRYPTION_KEY=local-key",
  "POSTGRES_USER=postgres",
  "POSTGRES_PASSWORD=local-password",
].join("\n");

interface DeployOptions {
  envFile?: string;
  stacks?: object[];
  saved?: unknown;
  inspectStatus?: number;
  image?: string | null;
}

async function deploy({
  envFile = localEnv,
  image = "ghcr.io/ericocesar/agents:sha-new",
  stacks = [stack],
  saved = savedEnv,
  inspectStatus = 200,
}: DeployOptions = {}) {
  const dir = await mkdtemp(join(tmpdir(), "agents-portainer-deploy-"));
  const requests: { method: string; path: string; body: string }[] = [];
  const server = createServer(async (req, res) => {
    const path = req.url ?? "";
    const method = req.method ?? "";
    let body = "";
    for await (const chunk of req) body += chunk.toString();
    requests.push({ method, path, body });
    const reply = (status: number, data: unknown) => {
      res.writeHead(status, { "Content-Type": "application/json" });
      res.end(JSON.stringify(data));
    };
    if (method === "GET" && path.startsWith("/api/stacks?")) {
      reply(200, stacks);
    } else if (method === "GET" && path === "/api/stacks/127") {
      reply(inspectStatus, { ...stack, Env: saved });
    } else if (method === "GET" && path === "/api/endpoints/1/docker/swarm") {
      reply(200, { ID: "example-swarm" });
    } else if (
      (method === "PUT" && path === "/api/stacks/127?endpointId=1") ||
      (method === "POST" &&
        path === "/api/stacks/create/swarm/string?endpointId=1")
    ) {
      reply(200, { ...stack, Env: savedEnv });
    } else {
      reply(404, {});
    }
  });

  try {
    await new Promise<void>((resolve) =>
      server.listen(0, "127.0.0.1", resolve),
    );
    const { port } = server.address() as AddressInfo;
    await mkdir(join(dir, "scripts"));
    const infra = join(dir, ".github/infra");
    await mkdir(infra, { recursive: true });
    const script = join(dir, "scripts/deployportainer.sh");
    await copyFile(join(repo, "scripts/deployportainer.sh"), script);
    await copyFile(
      join(repo, ".github/infra/stack-prod.yml"),
      join(infra, "stack-prod.yml"),
    );
    if (envFile !== "") {
      await Bun.write(
        join(infra, ".env.deploy.prod"),
        `PORTAINER_URL=http://127.0.0.1:${port}\nPORTAINER_API_KEY=fake\nPORTAINER_ENDPOINT_ID=1\n${envFile}\n`,
      );
    }
    if (image !== null) {
      await Bun.write(join(infra, ".last-ghcr-image"), `${image}\n`);
    }
    const proc = Bun.spawn(["bash", script, "prod"], {
      stdout: "pipe",
      stderr: "pipe",
    });
    const [exitCode, stdout, stderr] = await Promise.all([
      proc.exited,
      new Response(proc.stdout).text(),
      new Response(proc.stderr).text(),
    ]);
    const mutations = requests.filter(({ method }) => method !== "GET");
    return { exitCode, output: stdout + stderr, mutations };
  } finally {
    server.close();
    await rm(dir, { recursive: true, force: true });
  }
}

test("deployment applies the local file and preserves other Portainer variables", async () => {
  const result = await deploy();
  expect(result.exitCode).toBe(0);
  expect(result.mutations).toHaveLength(1);
  const request = result.mutations[0];
  expect(request?.method).toBe("PUT");
  const { env } = JSON.parse(request?.body ?? "");
  expect(
    Object.fromEntries(
      env.map(({ name, value }: { name: string; value: string }) => [
        name,
        value,
      ]),
    ),
  ).toEqual({
    CORS_ORIGIN: "https://agents.example.com",
    ENCRYPTION_KEY: "local-key",
    EXTRA_OPTION: "",
    JWT_SECRET: "local-jwt",
    POSTGRES_PASSWORD: "local-password",
    POSTGRES_USER: "postgres",
    PUBLIC_URL: "https://agents.example.com",
  });
  expect(result.output).not.toContain("local-jwt");
  expect(result.output).not.toContain("local-password");
});

test("the production deploy uses the configured endpoint and pins Postgres to swbolt-man", async () => {
  const result = await deploy({
    stacks: [{ ...stack, Id: 9, EndpointId: 2 }, stack],
  });
  expect(result.exitCode).toBe(0);
  expect(result.mutations).toHaveLength(1);
  const request = result.mutations[0];
  expect(request?.path).toBe("/api/stacks/127?endpointId=1");
  const compose = parse(JSON.parse(request?.body ?? "").stackFileContent);
  expect(compose.services.agents.image).toBe(
    "ghcr.io/ericocesar/agents:sha-new",
  );
  expect(compose.services.postgres_agents.deploy.placement.constraints).toEqual(
    ["node.hostname == swbolt-man"],
  );
});

test.each([
  { label: "inspect fails", inspectStatus: 503 },
  { label: "saved configuration is malformed", saved: { password: "invalid" } },
  { label: "the deploy env file is missing", envFile: "" },
  {
    label: "the local password is blank",
    envFile: localEnv.replace("=local-password", "="),
  },
  { label: "the image file is missing", image: null },
  {
    label: "the image belongs to a different registry repository",
    image: "ghcr.io/other/agents:sha-new",
  },
])("production refuses to update when $label", async (fixture) => {
  const result = await deploy(fixture);
  expect(result.exitCode).toBe(1);
  expect(result.mutations).toHaveLength(0);
});

test("initial creation uses the local env file and defaults CORS to the public URL", async () => {
  const result = await deploy({ stacks: [], envFile: localEnv });
  expect(result.exitCode).toBe(0);
  expect(result.mutations).toHaveLength(1);
  const request = result.mutations[0];
  expect(request?.method).toBe("POST");
  expect(JSON.parse(request?.body ?? "").env).toContainEqual({
    name: "CORS_ORIGIN",
    value: "https://agents.example.com",
  });
});

test("initial creation requires production variables", async () => {
  const result = await deploy({ stacks: [], envFile: "LOG_LEVEL=info" });
  expect(result.exitCode).toBe(1);
  expect(result.mutations).toHaveLength(0);
});

test.each([0, 1])(
  "only a successful amd64 build and push records the image (push exit %i)",
  async (pushExit) => {
    const dir = await mkdtemp(join(tmpdir(), "agents-ghcr-build-"));
    try {
      const bin = join(dir, "bin");
      await mkdir(bin);
      await mkdir(join(dir, "scripts"));
      await mkdir(join(dir, ".github/infra"), { recursive: true });
      const script = join(dir, "scripts/build-and-push-ghcr.sh");
      await copyFile(join(repo, "scripts/build-and-push-ghcr.sh"), script);
      const marker = join(dir, ".github/infra/.last-ghcr-image");
      const previous = "ghcr.io/ericocesar/agents:sha-old\n";
      await Bun.write(marker, previous);
      const log = join(dir, "docker.log");
      const commands = {
        git: '#!/bin/sh\ncase "$*" in\n*--short*) echo 123abcd;;\n*--abbrev-ref*) echo develop;;\n*) exit 1;;\nesac\n',
        bun: "#!/bin/sh\nexit 0\n",
        docker:
          '#!/bin/sh\nprintf "%s\\n" "$*" >> "$TEST_DOCKER_LOG"\ncase "$*" in "image push "*) exit "$TEST_PUSH_EXIT";; esac\n',
      };
      for (const [name, body] of Object.entries(commands)) {
        const path = join(bin, name);
        await Bun.write(path, body);
        await chmod(path, 0o755);
      }
      const proc = Bun.spawn(["bash", script], {
        cwd: bin,
        env: {
          PATH: `${bin}:${process.env.PATH}`,
          PROJECT_NAME: "agents",
          PLATFORMS: "linux/arm64,linux/amd64",
          TEST_DOCKER_LOG: log,
          TEST_PUSH_EXIT: String(pushExit),
        },
        stdout: "ignore",
        stderr: "ignore",
      });
      expect(await proc.exited).toBe(pushExit);
      const calls = await Bun.file(log).text();
      expect(calls).toMatch(/buildx build --platform linux\/amd64 --load/);
      expect(calls).not.toContain("linux/arm64");
      expect(calls).toContain("image push ghcr.io/ericocesar/agents:");
      expect(await Bun.file(marker).text()).toBe(
        pushExit === 0 ? "ghcr.io/ericocesar/agents:sha-123abcd\n" : previous,
      );
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  },
);
