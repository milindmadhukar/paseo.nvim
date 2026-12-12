--- Hosts the local daemon manages, found rather than configured.

local t = require "tests.spec.helpers"
local eq, truthy = t.eq, t.truthy

local PC = "srv_pc000000000"
local SELF = "srv_self00000000"

local function directory(entries)
  return { supported = true, self = { serverId = SELF, label = "laptop" }, hosts = entries }
end

local function pc(fields)
  return vim.tbl_extend("force", {
    registrationId = "reg_pc",
    serverId = PC,
    label = "Caleb Desktop",
    enabled = true,
    status = "online",
  }, fields or {})
end

---Run `fn` against a fresh host registry built from `opts`, and put the
---default one back whatever happens.
local function with_hosts(opts, fn)
  local config = require "paseo.config"
  local hosts = require "paseo.hosts"
  config.setup(opts)
  hosts.reset()
  hosts.setup()
  local ok, err = pcall(fn, hosts)
  config.setup {}
  hosts.reset()
  hosts.setup()
  if not ok then
    error(err, 0)
  end
end

local function test_discovered()
  with_hosts({}, function(hosts)
    eq("discover: one local host before anything is found", hosts.count(), 1)
    eq("discover: and it is the one asked", hosts.local_id(), "local")

    local removed = hosts.set_discovered(
      directory {
        pc(),
        -- Itself, listed or not, is never a second host.
        pc { registrationId = "reg_self", serverId = SELF, label = "laptop" },
        -- Not yet connected once: nothing to route to.
        (function()
          local entry = pc { registrationId = "reg_new", label = "pending" }
          entry.serverId = nil
          return entry
        end)(),
        pc { registrationId = "reg_off", serverId = "srv_off00000000", label = "off", enabled = false },
      },
      "local"
    )
    eq("discover: nothing removed the first time", removed, {})
    eq("discover: the managed host joins, and only it", hosts.count(), 2)
    local host = hosts.get "caleb-desktop"
    truthy("discover: under its label, made an alias", host ~= nil)
    eq("discover: reached through the local host", host and host.connections[1], {
      id = "routed",
      type = "routed",
      server_id = PC,
      via = "local",
    })
    eq("discover: its identity known before it connects", host and host.server_id, PC)
    eq("discover: it is not local", host and host.local_host, false)
    eq("discover: found by serverId too", hosts.get(PC), host)
    eq("discover: the combined view comes on", hosts.filter(), "*")
    eq("discover: the selected host stays the local one", hosts.selected(), "local")

    hosts.update("caleb-desktop", { status = "online" })
    hosts.set_discovered(directory { pc { status = "offline", label = "Caleb Desktop" } }, "local")
    eq("discover: a status change keeps the same host", hosts.get "caleb-desktop", host)
    eq("discover: and what it is connected as", host.status, "online")
    eq("discover: the daemon's view of it is kept beside", host.remote_status, "offline")

    hosts.setup()
    eq("discover: a setup() does not forget it", hosts.get "caleb-desktop", host)

    removed = hosts.set_discovered(directory {}, "local")
    eq("discover: gone from the directory is gone", removed, { "caleb-desktop" })
    eq("discover: back to one host", hosts.count(), 1)
    eq("discover: and to that host's view", hosts.filter(), "local")
  end)
end

local function test_configured_wins()
  local opts = {
    paseo = {
      hosts = {
        laptop = { connections = { { type = "local" } } },
        pc = {
          label = "PC",
          connections = { { type = "routed", server_id = PC } },
          paths = { { local_root = "/l", remote_root = "/r" } },
        },
      },
    },
  }
  with_hosts(opts, function(hosts)
    hosts.set_discovered(directory { pc() }, "laptop")
    eq("configured: a routed host in config is not discovered twice", hosts.count(), 2)
    eq("configured: and keeps its own paths", hosts.to_remote("pc", "/l/x"), "/r/x")
  end)

  -- A relay host's identity is in its offer, so it is known up front too.
  local offer = vim.base64.encode(vim.json.encode {
    v = 2,
    serverId = PC,
    daemonPublicKeyB64 = "k",
    relay = { endpoint = "relay.example:443" },
  })
  opts.paseo.hosts.pc.connections = { { type = "relay", offer = "https://x/#offer=" .. offer } }
  with_hosts(opts, function(hosts)
    hosts.set_discovered(directory { pc() }, "laptop")
    eq("configured: nor is a relay host whose offer names it", hosts.count(), 2)
  end)

  -- One whose identity is only learned on connecting: the duplicate goes then.
  opts.paseo.hosts.pc.connections = { { type = "direct", address = "pc:6767" } }
  with_hosts(opts, function(hosts)
    hosts.set_discovered(directory { pc() }, "laptop")
    eq("configured: a direct host is not known yet, so both are listed", hosts.count(), 3)
    hosts.update("pc", { server_id = PC, status = "online" })
    eq("configured: once it says who it is, the discovered one goes", hosts.count(), 2)
    eq("configured: and the configured one is not marked a duplicate", hosts.get("pc").status, "online")
  end)

  -- A discovered label that is a configured alias already.
  opts.paseo.hosts.pc = nil
  opts.paseo.hosts["caleb-desktop"] = { connections = { { type = "direct", address = "x:1" } } }
  with_hosts(opts, function(hosts)
    hosts.set_discovered(directory { pc() }, "laptop")
    truthy("configured: a clashing label falls back to the serverId", hosts.get(PC) ~= nil)
    eq("configured: as the alias", hosts.get(PC).id, PC)
  end)
end

local function test_off()
  with_hosts({ paseo = { discover_hosts = false } }, function(hosts)
    eq("off: nothing to ask", hosts.discovery(), nil)
    hosts.set_discovered(directory { pc() }, "local")
    eq("off: and nothing added", hosts.count(), 1)
  end)
  with_hosts({ paseo = { discover_hosts = { paths = { { local_root = "/a", remote_root = "/b" } } } } }, function(hosts)
    hosts.set_discovered(directory { pc() }, "local")
    eq("paths: a discovered host maps with the shared paths", hosts.to_remote("caleb-desktop", "/a/x"), "/b/x")
  end)
  with_hosts({}, function(hosts)
    hosts.set_discovered({ supported = false, hosts = {} }, "local")
    eq("old daemon: no connected hosts, no change", hosts.count(), 1)
  end)
end

local function test_config()
  local config = require "paseo.config"
  local ok = pcall(config.setup, { paseo = { hosts = { pc = { connections = { { type = "routed" } } } } } })
  eq("config: a routed connection needs its server_id", ok, false)
  ok = pcall(config.setup, {
    paseo = {
      hosts = {
        pc = { connections = { { type = "routed", server_id = PC, via = "nowhere" } } },
      },
    },
  })
  eq("config: and routes only via a host that is configured", ok, false)
  ok = pcall(config.setup, { paseo = { discover_hosts = "yes" } })
  eq("config: discover_hosts is a boolean or a table", ok, false)
  eq("config: on by default", (pcall(config.setup, {})) and config.get().paseo.discover_hosts, true)
end

local function test_bridge()
  local bridge = require "paseo.bridge"
  local old_request, old_wait, old_stop = bridge.request, bridge.DISCOVER_WAIT, bridge.stop
  local ok, err = pcall(with_hosts, {}, function(hosts)
    local asked = {}
    bridge.request = function(op, _, callback, host_id)
      asked[#asked + 1] = op .. "@" .. tostring(host_id)
      callback(nil, directory { pc() })
    end
    local done = false
    bridge._discover(hosts.get "local", function()
      done = true
    end)
    eq("bridge: the local host is asked to follow its hosts", asked, { "hosts.follow@local" })
    truthy("bridge: the start waits for the answer", done)
    eq("bridge: which adds the host", hosts.count(), 2)

    asked, done = {}, false
    bridge._discover(hosts.get "caleb-desktop", function()
      done = true
    end)
    eq("bridge: a remote host is never asked for ITS hosts", asked, {})
    truthy("bridge: and goes straight on", done)

    -- A daemon that never answers holds nothing up.
    bridge.DISCOVER_WAIT = 20
    bridge.request = function() end
    done = false
    bridge._discover(hosts.get "local", function()
      done = true
    end)
    vim.wait(500, function()
      return done
    end, 5)
    truthy("bridge: an unanswered directory is waited on only briefly", done)
  end)
  bridge.request, bridge.DISCOVER_WAIT, bridge.stop = old_request, old_wait, old_stop
  if not ok then
    error(err, 0)
  end
end

local function test_lists()
  local bridge = require "paseo.bridge"
  local workspaces = require "paseo.workspaces"
  local old = { request = bridge.request, ensure = bridge.ensure }
  local ok, err = pcall(with_hosts, {}, function(hosts)
    bridge.ensure = function(fn)
      fn(nil)
    end
    bridge.request = function(op, _, callback, host_id)
      if op == "hosts.follow" then
        return callback(nil, directory { pc() })
      end
      if op == "workspaces.list" then
        if host_id == "local" then
          return callback(nil, { entries = { { id = "w1", name = "here", directory = "/l/here" } } })
        end
        return callback(nil, { entries = { { id = "w2", name = "there", directory = "/home/me/there" } } })
      end
      callback(nil, {})
    end
    local got
    workspaces.list_visible(function(list)
      got = list
    end)
    eq("lists: one host lists only its own", got and #got, 1)

    bridge._discover(hosts.get "local", function() end)
    workspaces.list_visible(function(list)
      got = list
    end)
    eq("lists: with a discovered host, both hosts' work", got and #got, 2)
    local by_host = {}
    for _, ws in ipairs(got or {}) do
      by_host[ws.hostId] = ws.name
    end
    eq("lists: each from its own host", by_host, { ["local"] = "here", ["caleb-desktop"] = "there" })

    bridge.request = function(op, _, callback, host_id)
      if op == "workspaces.list" and host_id ~= "local" then
        return callback "host_offline"
      end
      return callback(nil, { entries = { { id = "w1", name = "here", directory = "/l/here" } } })
    end
    local list_err
    workspaces.list_visible(function(list, e)
      got, list_err = list, e
    end)
    eq("lists: a host that is down leaves the rest", got and #got, 1)
    eq("lists: and is not an error", list_err, nil)
  end)
  bridge.request, bridge.ensure = old.request, old.ensure
  if not ok then
    error(err, 0)
  end
end

return {
  { "hosts: discovered from the daemon", test_discovered },
  { "hosts: configuration wins", test_configured_wins },
  { "hosts: discovery off, and its paths", test_off },
  { "hosts: config validation", test_config },
  { "hosts: the bridge discovers on connect", test_bridge },
  { "hosts: lists cover every host", test_lists },
}
