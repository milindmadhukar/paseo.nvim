--- `:checkhealth paseo`
---
--- Split into hard requirements (the review layer), which work with nothing
--- running, and the daemon the agent half needs.

local M = {}

local start, ok, warn, err, info =
  vim.health.start, vim.health.ok, vim.health.warn, vim.health.error, vim.health.info

---Run `<exe> --version`.
---
---Only ever called for `bun` and `node`. NOT for `paseo`: that binary is the
---Electron desktop app, and running it opens a window.
---Run `<exe> --version`.
---
---Only ever called for `bun` and `node`. NEVER for `paseo`: that binary is the
---Electron desktop app, and running it opens a window.
---@param exe string
---@return string|nil version line
local function version_of(exe)
  if vim.fn.executable(exe) == 0 then
    return nil
  end
  local res = vim.system({ exe, "--version" }, { text = true }):wait()
  if res.code ~= 0 then
    return nil
  end
  return vim.split(res.stdout or "", "\n")[1]
end

local function check_core()
  start "paseo.nvim: requirements"

  if vim.fn.has "nvim-0.11" == 1 then
    ok("neovim " .. tostring(vim.version()))
  else
    err "neovim 0.11+ is required (vim.system, vim.fs.dir, vim.validate by name)"
  end

  local git = version_of "git"
  if git then
    ok(git)
  else
    err "`git` is not executable; nothing in this plugin works without it"
  end

  -- No UI library. Every surface -- the Paseo tab, the sidebar, popups and
  -- dialogs -- is plain buffers. (nvzone/volt drew an older dashboard; a copy
  -- still installed is unused and can be removed.)
  if pcall(require, "volt") then
    info "nvzone/volt is installed but paseo.nvim no longer uses it -- safe to remove if nothing else needs it"
  end

  -- Where the palette comes from, because it changes what everything looks
  -- like and is the first thing to check when the colours look wrong.
  if vim.g.base46_cache then
    info "colours come from base46's palette (NvChad)"
  else
    info "colours are derived from Diagnostic*/Added/Removed/Function/Comment"
  end

  -- A Nerd Font cannot be detected from inside Neovim -- the terminal owns the
  -- font and tells us nothing about it. What CAN be checked is that the glyphs
  -- we are about to draw are non-empty, which is the failure that has actually
  -- happened twice: the bytes of a Private Use Area glyph go missing from a
  -- source file, and an empty icon draws as nothing rather than as an error.
  local icons = require "paseo.ui.icons"
  local blank = {}
  for name, glyph in pairs(icons.all()) do
    if vim.api.nvim_strwidth(glyph) < 1 then
      blank[#blank + 1] = name
    end
  end
  if #blank > 0 then
    table.sort(blank)
    err(
      ("%d glyphs in the icon registry are EMPTY and will draw as nothing: %s"):format(
        #blank,
        table.concat(blank, ", ")
      )
    )
  else
    info(
      ("%d glyphs in the registry, all non-empty -- a Nerd Font is required and "):format(
        vim.tbl_count(icons.all())
      ) .. "cannot be detected from here; if you see boxes, that is the font"
    )
  end

  -- The style, since it is the first thing someone changes and the last thing
  -- they remember changing.
  local style = require("paseo.ui.style").get()
  info(("ui.style: %s cards, %s border"):format(style.card, style.border))
end

local function check_paseo()
  local daemon = require "paseo.daemon"
  start "paseo.nvim: the Paseo daemon"

  -- WHICH `paseo` is on PATH matters, and it is worth reporting.
  --
  -- There are two executables. `/usr/bin/paseo` is the CLI: a wrapper that
  -- execs the Electron binary with ELECTRON_RUN_AS_NODE=1, so it runs as plain
  -- Node -- headless, clean stdout, parseable --json. `/opt/Paseo/Paseo` is
  -- the desktop app, and running THAT opens a window and writes startup logs
  -- into whatever you were trying to parse.
  --
  -- A stale symlink from a CLI-only install can leave the desktop binary
  -- shadowing the CLI, which looks exactly like the CLI being broken.
  if vim.fn.executable "paseo" == 1 then
    local resolved = vim.fn.resolve(vim.fn.exepath "paseo")
    if resolved:match "resources/bin/paseo$" then
      ok(("`paseo` -> %s (the headless CLI)"):format(resolved))
    else
      warn(
        ("`paseo` resolves to %s, the DESKTOP binary -- running it opens a window. "):format(
          resolved
        ) .. "Point it at /usr/bin/paseo instead."
      )
    end
    info "nothing here shells out to it regardless; the daemon is reached over its WebSocket"
  end

  -- Endpoint discovery, reported candidate by candidate: "no daemon" and
  -- "a daemon somewhere else" look identical from a single failed probe.
  if vim.fn.executable "curl" == 0 then
    info "`curl` not found; skipped daemon discovery"
    return
  end

  local found = false
  for _, endpoint in ipairs(daemon.candidates()) do
    local probe = daemon.probe(endpoint)
    local label = ("%s (%s)"):format(endpoint.ws, endpoint.source)

    if probe.needs_password then
      -- Still a hit. A daemon that wants a password is a daemon.
      warn(("%s -> 401, daemon is up but wants a password"):format(label))
      found = true
      break
    elseif probe.reachable then
      local version = probe.info and probe.info.version or "?"
      local host = probe.info and probe.info.hostname or "?"
      ok(("%s -> up, Paseo %s on %s"):format(label, version, host))

      -- The terminal surface degrades rather than failing, so say which half
      -- you are getting. Without `terminal-restore-modes` a terminal opens on
      -- a blank screen and fills as it produces output, instead of showing you
      -- the session you just joined -- which looks like a broken attach and is
      -- really an old daemon.
      local features = (probe.info and probe.info.features) or {}
      if features["terminal-restore-modes"] then
        ok "terminals restore their scrollback on attach"
      else
        info "this daemon has no terminal-restore-modes; attaching falls back to a plain capture"
      end

      found = true
      break
    else
      info(("%s -> no answer"):format(label))
    end
  end

  if not found then
    warn "no daemon answered; start the Paseo app, then re-run this check"
  end

  -- The sidecar's runtime. Bun is preferred (it is what the rest of the stack
  -- uses); node >= 22 also satisfies @getpaseo/client.
  local bun = version_of "bun"
  local node = version_of "node"
  if bun then
    ok("bun " .. bun .. " (sidecar runtime)")
  elseif node then
    ok("node " .. node .. " (sidecar runtime; bun is preferred)")
  else
    warn "neither bun nor node found; the push-based agent status column needs one"
  end

  -- The sidecar process itself: up or not, and how many agents it can see.
  -- (`require("paseo.bridge").stop()` shuts it down; the next request starts
  -- it again.)
  local bridge = require "paseo.bridge"
  if bridge.running() then
    local seen = #require("paseo.agents").all "*"
    ok(("sidecar running; %d agent(s) in its directory"):format(seen))
  else
    info "sidecar not running (it starts on the first request)"
  end

  -- Hosts the local daemon manages (`paseo host ls`, the app's host list),
  -- reached through it. Only known once the sidecar has asked.
  local hosts = require "paseo.hosts"
  if not hosts.discovery() then
    info "host discovery is off (paseo.discover_hosts = false)"
    return
  end
  local any = false
  for _, host in ipairs(hosts.all()) do
    if host.discovered then
      any = true
      local line = ("host %s (%s), through %s: %s"):format(
        host.label or host.id,
        host.server_id or "?",
        host.connections[1].via or "the local daemon",
        host.remote_status or "unknown"
      )
      if host.remote_status == "online" then
        ok(line)
      else
        warn(line .. (host.remote_error and (" -- " .. host.remote_error) or ""))
      end
    end
  end
  if not any then
    if bridge.running() then
      info "the local daemon manages no other hosts; add one with `paseo host add <pairing link or host:port>`"
    else
      info "the hosts the local daemon manages are listed once the sidecar has started"
    end
  end
end

---Pasting an image needs a helper. Neovim's own clipboard is text, so a
---missing reader is not a broken install -- it is the difference between
---<C-v> working in the composer and `:Paseo image <path>` being the only way.
local function check_images()
  start "paseo.nvim: images"

  local usable, installed = {}, {}
  for _, reader in ipairs(require("paseo.image").readers()) do
    installed[#installed + 1] = reader.name
    if reader.available then
      usable[#usable + 1] = reader.name
    end
  end

  if #usable > 0 then
    ok(("clipboard images via %s"):format(table.concat(usable, ", ")))
  else
    warn(
      "no usable clipboard image reader: install wl-paste (Wayland), xclip (X11) "
        .. "or pngpaste (macOS). Pasting an image's path or file:// URL into the composer works regardless."
    )
    info(("looked for: %s"):format(table.concat(installed, ", ")))
  end

  -- PICTURES IN THE CONVERSATION (|paseo-images-transcript|). The chips and
  -- the float work everywhere; drawing the picture is snacks.nvim's, in a
  -- terminal with kitty graphics. Health may block on the terminal's answer,
  -- which the transcript never does.
  local opts = require("paseo.config").get().ui.images or {}
  if opts.enabled == false then
    info "pictures in the conversation: off (ui.images.enabled = false)"
    return
  end
  local has_snacks, snacks = pcall(require, "snacks")
  local image = has_snacks and type(snacks) == "table" and snacks.image
  if not image then
    info "pictures in the conversation: chips and a float that describes the file; install snacks.nvim to draw them"
    return
  end
  if image.config and image.config.enabled == false then
    warn "snacks.nvim's image module is disabled (image.enabled = false), so pictures are not drawn"
    return
  end
  local detected = pcall(image.terminal.detect)
  local env = detected and image.terminal.env() or {}
  local name = env.name ~= "" and env.name or "this terminal"
  if env.supported and env.placeholders then
    ok(("pictures in the conversation: thumbnails and full size, via snacks.nvim in %s"):format(name))
  elseif env.supported then
    warn(("%s has kitty graphics without unicode placeholders: the float draws a picture, the thumbnails do not"):format(name))
  else
    warn(("%s does not speak the kitty graphics protocol (kitty, Ghostty, WezTerm do): chips and a described float only"):format(name))
  end
  if vim.env.TMUX then
    local passthrough = vim.fn.system({ "tmux", "show", "-gv", "allow-passthrough" }):gsub("%s+$", "")
    if passthrough == "off" or passthrough == "" then
      info "in tmux: snacks turns on allow-passthrough per pane; `set -g allow-passthrough on` makes it stick"
    end
  end
  if vim.fn.executable "magick" == 1 or vim.fn.executable "convert" == 1 then
    ok "ImageMagick found: every picture format, not only PNG"
  else
    warn "ImageMagick (magick) not found: only PNG pictures are drawn"
  end
end

---Whether anything on this machine can hold a microphone open.
---
---Reported for the same reason the image readers are: the failure is a key
---that appears to do nothing, and the fix is one package away but only if you
---know which.
local function check_voice()
  start "paseo.nvim: dictation"

  local voice = require("paseo.config").get().voice or {}
  if voice.enabled == false then
    info "disabled (voice.enabled = false)"
    return
  end

  local recorder, why = require("paseo.voice").recorder()
  if recorder then
    ok(
      ("%s at %dHz, on %s"):format(
        table.concat(recorder.cmd, " "),
        voice.rate or 16000,
        voice.key or "(no key bound)"
      )
    )
  else
    warn(why or "no recorder")
  end

  -- The daemon has to be able to transcribe, and that is a separate thing from
  -- having a microphone: it answers `dictation_stream_error` with a reason --
  -- models not downloaded, most often -- and nothing here can find that out
  -- without opening a stream.
  info "the daemon does the transcribing; if it has no speech model it says so when you press the key"
end

---The bundled agent skills, and whether anything can see them.
---
---THIS SECTION IS THE POINT. The skills only load when an agent's cwd is
---inside this repository, so the projects they describe -- multi-repo
---workspaces -- never see them, and the only way anyone learned they existed
---was by accident. Naming them in the check people already run is the fix;
---the installer is just what you type next.
local function check_skills()
  start "paseo.nvim: agent skills"

  local skills = require "paseo.skills"
  local plugin = require "paseo.plugin"

  local root = plugin.root()
  if not root then
    return err "cannot locate this plugin's own directory; skills cannot be installed"
  end

  local bundled = skills.bundled()
  if #bundled == 0 then
    return err(
      ("no skills found in %s/%s — an archive that dropped dotfiles, or an incomplete install"):format(
        vim.fn.fnamemodify(root, ":~"),
        skills.DIR
      )
    )
  end

  for _, skill in ipairs(bundled) do
    info(("%s — %s"):format(skill.name, (skill.description or ""):sub(1, 70)))
  end

  local dirs = skills.targets "global" or {}
  for _, dir in ipairs(dirs) do
    local short = vim.fn.fnamemodify(dir, ":~")
    local installed, problems = 0, {}
    for _, skill in ipairs(bundled) do
      local at = skills.inspect(skill, dir)
      if at == "ours_link" or at == "ours_copy" then
        installed = installed + 1
      elseif at ~= "absent" then
        problems[#problems + 1] = ("%s: %s"):format(skill.name, at)
      end
    end

    if installed == #bundled then
      ok(("%s — all %d installed"):format(short, installed))
    elseif installed == 0 then
      warn(("%s — none installed; run `:lua require('paseo.skills').install()`"):format(short))
    else
      warn(
        ("%s — %d of %d installed; run `:lua require('paseo.skills').install()`"):format(
          short,
          installed,
          #bundled
        )
      )
    end
    for _, problem in ipairs(problems) do
      warn(("%s: %s"):format(short, problem))
    end
  end

  -- Said only where it applies. An agent whose cwd is a member worktree reads
  -- project skills from that repo, not from the project root two levels up --
  -- so a project install is invisible to exactly the agent these are for, and
  -- somebody will otherwise reach for it as "the tidier option".
  local project = skills.targets "project"
  if project then
    info(
      "a `project` install lands at "
        .. vim.fn.fnamemodify(project[1] or "?", ":~")
        .. ", which an agent working inside a member worktree does NOT read"
    )
  end
end

function M.check()
  check_core()
  check_paseo()
  check_images()
  check_voice()
  check_skills()
end

return M
