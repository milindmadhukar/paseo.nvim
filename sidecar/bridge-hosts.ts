import { emit, guarded, type Ops } from "./bridge-io.ts";
import { BridgeConnection } from "./bridge-connection.ts";

/**
 * The hosts a daemon manages: what `paseo host ls` prints, and what the app's
 * host list is built from. Each one can be reached THROUGH this daemon (see
 * `Route` in bridge-connection.ts), so a client that knows this list needs no
 * address, password or pairing link of its own.
 */

export type HostEntry = {
  registrationId: string;
  serverId: string | null;
  label: string | null;
  enabled: boolean;
  status: string;
  error: string | null;
  target: string | null;
};

export type HostDirectory = {
  supported: boolean;
  self: { serverId: string; label: string } | null;
  hosts: HostEntry[];
};

/** The daemon's directory, reduced to what Lua uses. Never the target's secrets. */
export function describeHosts(directory: any): HostDirectory {
  const self = directory?.self;
  return {
    supported: true,
    self:
      self && typeof self.serverId === "string"
        ? { serverId: self.serverId, label: String(self.label ?? self.serverId) }
        : null,
    hosts: (Array.isArray(directory?.hosts) ? directory.hosts : []).map(
      (host: any): HostEntry => ({
        registrationId: String(host.registrationId),
        serverId: typeof host.serverId === "string" ? host.serverId : null,
        label: typeof host.label === "string" && host.label !== "" ? host.label : null,
        enabled: host.enabled !== false,
        status: String(host.status ?? "offline"),
        error: host.error?.message ? String(host.error.message) : null,
        // A description ("relay", "tcp 10.0.0.2:6767"), not the connection
        // itself: a pairing offer is a credential and does not leave the daemon.
        target: typeof host.targetDescription === "string" ? host.targetDescription : null,
      }),
    ),
  };
}

const UNSUPPORTED: HostDirectory = { supported: false, self: null, hosts: [] };

function supported(ctx: BridgeConnection): boolean {
  return ctx.raw().getLastServerInfoMessage()?.features?.connectedHosts === true;
}

export function hostOps(ctx: BridgeConnection): Ops {
  let following: { release: () => Promise<void> } | null = null;

  return {
    /** One look at the directory. A daemon without connected hosts has none. */
    async "hosts.list"() {
      if (!supported(ctx)) return UNSUPPORTED;
      return describeHosts(await ctx.raw().listHosts());
    },

    /**
     * Follow the directory for the life of the connection: a host coming
     * online, dropping, or being added with `paseo host add` arrives as a
     * `hosts` event carrying the WHOLE directory, so Lua never has to merge.
     * The first snapshot is the reply; later ones are a reconnect, and are
     * pushed like any change.
     */
    async "hosts.follow"() {
      if (!supported(ctx)) return UNSUPPORTED;
      if (following) {
        return describeHosts(await ctx.raw().listHosts());
      }
      const observation: any = ctx.raw().observeHosts();
      let first = true;
      observation.subscribe({
        snapshot: guarded("hosts", (snapshot: any) => {
          if (first) {
            first = false;
            return;
          }
          emit("hosts", describeHosts(snapshot));
        }),
        update: guarded("hosts", (message: any) => {
          if (message?.type !== "hosts.changed") return;
          emit("hosts", describeHosts(message.payload?.directory));
        }),
      });
      following = observation;
      ctx.addCleanup(async () => {
        const held = following;
        following = null;
        await held?.release().catch(() => {});
      });
      return describeHosts(await observation.ready);
    },
  };
}
