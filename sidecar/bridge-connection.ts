import { createPaseoApi } from "@getpaseo/client";
import { DaemonClient } from "@getpaseo/client/internal/daemon-client";
import { createHostChannelTransport } from "@getpaseo/client/internal/hosts";
import { randomUUID } from "node:crypto";
import { need, type Ops } from "./bridge-io.ts";

export type Unsubscribe = { release?: () => Promise<void> } & (() => void);
export type TimelineEntry = {
  timeline: Unsubscribe;
  state?: (() => void) | null;
};

// The typed SDK and raw setters share one socket. Subscriptions belong here so
// a stopped sidecar releases everything before the bounded process exit.
/**
 * A daemon reached THROUGH another one. The managing daemon (usually the local
 * one) already holds the connection to every host registered with
 * `paseo host add`, pairing and E2EE included; a route asks it to carry this
 * client's frames to the host whose `serverId` this is.
 */
export type Route = { serverId: string };

export class BridgeConnection {
  daemon: DaemonClient | null = null;
  /**
   * The managing daemon a routed connection travels through. Null for a
   * direct one. Closed AFTER `daemon`, because the route lives on it.
   */
  origin: DaemonClient | null = null;
  private routeScope: string | null = null;
  client: ReturnType<typeof createPaseoApi> | null = null;
  // Two subscriptions per agent, not one. The timeline carries what the agent
  // SAYS; the state subscription carries what it IS -- mode, model, thinking
  // level, usage -- and those are not on the timeline at all. See
  // `timeline.subscribe` in bridge-timeline.ts.
  timelines = new Map<string, TimelineEntry>();
  private cleanups = new Set<() => void | Promise<void>>();
  /** A `followDirectory` in progress, for a second caller to wait on. */
  following: Promise<void> | null = null;
  directory: {
    subscription?: { release: () => Promise<void> };
    workspaces?: { release: () => Promise<void> };
  } | null = null;

  connected() {
    if (!this.client)
      throw new Error("not connected; send {op:'connect'} first");
    return this.client;
  }

  raw() {
    if (!this.daemon)
      throw new Error("not connected; send {op:'connect'} first");
    return this.daemon;
  }

  addCleanup(cleanup: () => void | Promise<void>): () => void {
    this.cleanups.add(cleanup);
    return () => this.cleanups.delete(cleanup);
  }

  async connect(
    url: string,
    password?: string,
    e2ee?: { enabled: true; daemonPublicKeyB64: string },
    route?: Route,
  ): Promise<Record<string, unknown>> {
    if (this.daemon || this.origin) await this.close();
    const direct = new DaemonClient({
      url,
      clientId: `paseo.nvim-${process.pid}`,
      clientType: "cli",
      ...(password ? { password } : {}),
      ...(e2ee ? { e2ee } : {}),
    });
    if (route) {
      this.origin = direct;
      await direct.connect();
      this.daemon = await this.openRoute(direct, route.serverId);
    } else {
      this.daemon = direct;
      await direct.connect();
    }
    this.client = createPaseoApi(this.daemon);
    const info = this.daemon.getLastServerInfoMessage();
    return {
      connected: true,
      serverId: info?.serverId,
      hostname: info?.hostname,
      version: info?.version,
    };
  }

  /**
   * The SDK's `hosts.client(serverId)` does this too, but hands back only the
   * typed API -- and this bridge needs the raw `DaemonClient` under it
   * (`ctx.raw()`) for everything the typed API does not cover. So the same
   * three steps, kept: open a route on the origin, carry a client over it,
   * and only turn reconnects on once the first handshake has landed.
   */
  private async openRoute(origin: DaemonClient, serverId: string): Promise<DaemonClient> {
    // Throws "Update the managing daemon to use connected hosts" when the
    // origin predates them -- the right message to show, as it stands.
    origin.requireConnectedHosts();
    const scopeId = randomUUID();
    this.routeScope = scopeId;
    const routeId = await origin.openHostRoute(serverId, scopeId);
    const routed = new DaemonClient({
      url: "ws://routed-host/ws",
      clientId: scopeId,
      clientType: "cli",
      transportFactory: createHostChannelTransport(origin, serverId, scopeId, routeId),
      reconnect: { enabled: false },
    });
    try {
      await routed.connect();
    } catch (error) {
      await routed.close().catch(() => {});
      origin.cancelHostRoute(scopeId);
      throw error;
    }
    routed.setReconnectEnabled(true);
    return routed;
  }

  async close(): Promise<void> {
    const cleanups = [...this.cleanups];
    this.cleanups.clear();
    for (const cleanup of cleanups) {
      try {
        await cleanup();
      } catch {
        /* teardown is best-effort */
      }
    }
    if (this.directory) {
      const held = this.directory;
      this.directory = null;
      await held.subscription?.release().catch(() => {});
      await held.workspaces?.release().catch(() => {});
    }
    for (const entry of this.timelines.values()) {
      try {
        entry.state?.();
        await (entry.timeline.release?.() ?? entry.timeline());
      } catch {
        /* teardown is best-effort */
      }
    }
    this.timelines.clear();
    if (this.daemon) await this.daemon.close();
    this.daemon = null;
    this.client = null;
    if (this.origin) {
      if (this.routeScope) this.origin.cancelHostRoute(this.routeScope);
      await this.origin.close();
    }
    this.origin = null;
    this.routeScope = null;
  }
}

export function connectionOps(ctx: BridgeConnection): Ops {
  return {
    async connect(req) {
      return await ctx.connect(
        String(need(req.url, "url")),
        req.password ? String(req.password) : undefined,
        req.e2ee && typeof req.e2ee === "object"
          ? {
              enabled: true,
              daemonPublicKeyB64: String(
                need(
                  (req.e2ee as Record<string, unknown>).daemonPublicKeyB64,
                  "e2ee.daemonPublicKeyB64",
                ),
              ),
            }
          : undefined,
        req.route && typeof req.route === "object"
          ? {
              serverId: String(
                need((req.route as Record<string, unknown>).serverId, "route.serverId"),
              ),
            }
          : undefined,
      );
    },
    async close() {
      await ctx.close();
      return { closed: true };
    },
  };
}
