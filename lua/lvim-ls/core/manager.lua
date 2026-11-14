-- lvim-ls: low-level LSP lifecycle manager.
-- Responsible for starting, attaching, detaching, enabling, and disabling LSP
-- clients on a per-buffer and per-project-root basis.  Also manages the EFM
-- language server aggregation and handles cleanup of stale servers after a
-- working-directory change.
--
---@module "lvim-ls.core.manager"

local uv = vim.uv
local state = require("lvim-ls.state")
local notify = require("lvim-ls.utils.notify")
local debug = require("lvim-ls.utils.debug")
local project = require("lvim-ls.core.project")
local dap = require("lvim-ls.core.dap")
local features = require("lvim-ls.core.features")

local M = {}

-- ── Private helpers ───────────────────────────────────────────────────────────

--- Returns a function that, given a starting path, walks up the directory tree
--- looking for any of the provided `markers` (file or directory names).
--- Returns the first ancestor directory that contains a marker, or nil.
---@param ... string  Marker file/directory names (e.g. ".git", "package.json")
---@return fun(startpath: string): string|nil
--- Does `dir` carry `marker`? A marker is an exact entry name (".git", "Cargo.toml"), a GLOB
--- ("*.sln", "*.csproj" — any entry matching it), or a FUNCTION `fun(dir): boolean`. Before the
--- glob/function forms, a server declaring ".sln" was stat'ing a file literally named ".sln" and
--- never matched, so its root silently fell back to .git / the cwd.
---@param dir string
---@param marker string|fun(dir: string): boolean
---@return boolean
local function marker_in(dir, marker)
    if type(marker) == "function" then
        return marker(dir) == true
    end
    if type(marker) ~= "string" then
        return false
    end
    if marker:find("[%*%?%[]") then
        return #vim.fn.glob(dir .. "/" .. marker, true, true) > 0
    end
    return uv.fs_stat(dir .. "/" .. marker) ~= nil
end

local function root_pattern(...)
    local markers = { ... }
    return function(startpath)
        if not startpath or #startpath == 0 then
            return nil
        end
        local path = uv.fs_realpath(startpath) or startpath
        local stat = uv.fs_stat(path)
        if stat and stat.type == "file" then
            path = vim.fn.fnamemodify(path, ":h")
        end
        while path and #path > 0 do
            for _, marker in ipairs(markers) do
                if marker_in(path, marker) then
                    return path
                end
            end
            local parent = vim.fn.fnamemodify(path, ":h")
            if parent == path then
                break
            end
            path = parent
        end
        return nil
    end
end

--- Returns true when `bufnr` is a valid buffer backed by a file on disk.
---@param bufnr integer
---@return boolean
--- A Neovim embedded as the lvim-fuzzy preview (it sets g:lvim_fuzzy_preview) only SHOWS files while the
--- finder moves: starting language servers there would spin one up per previewed file for nothing.
---@return boolean
local function preview_instance()
    return vim.g.lvim_fuzzy_preview ~= nil
end

local function is_real_file_buffer(bufnr)
    if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
        return false
    end
    local name = vim.api.nvim_buf_get_name(bufnr)
    return name ~= nil and name ~= ""
end

--- Returns true when `client_id` is currently attached to `bufnr`.
---@param client_id integer
---@param bufnr     integer|nil
---@return boolean
local function is_client_attached_to_buffer(client_id, bufnr)
    if not client_id then
        return false
    end
    if not bufnr or bufnr == 0 then
        bufnr = vim.api.nvim_get_current_buf()
    end
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return false
    end
    local ok, clients = pcall(vim.lsp.get_clients, { bufnr = bufnr })
    if not ok or type(clients) ~= "table" then
        return false
    end
    for _, c in ipairs(clients) do
        if c and c.id == client_id then
            return true
        end
    end
    return false
end

-- Clients already warned about a failing on_attach hook (one WARN per client, not per save).
---@type table<integer, boolean>
local attach_warned = {}

--- Run the attach hooks — global on_attach, the server's own on_attach, then feature wiring —
--- for `client` on `bufnr`. Surfaces the FIRST failure per client as a WARN instead of silently
--- swallowing it in a bare pcall (a broken keymap/hook was previously invisible).
---@param client any
---@param bufnr  integer
---@param server_on_attach fun(client: any, bufnr: integer)|nil
local function run_attach_hooks(client, bufnr, server_on_attach)
    local function guard(fn)
        if type(fn) ~= "function" then
            return
        end
        local ok, err = pcall(fn, client, bufnr)
        if not ok and client and not attach_warned[client.id] then
            attach_warned[client.id] = true
            notify(
                string.format("%s: on_attach hook failed: %s", client.name or "lsp", tostring(err)),
                vim.log.levels.WARN
            )
        end
    end
    guard(state.config.on_attach)
    guard(server_on_attach)
    guard(features.apply_buffer_features)
end

-- ── Internal EFM config builder ───────────────────────────────────────────────

--- The configured EFM binary name (config.efm.executable, default "efm-langserver").
---@return string
local function efm_executable()
    return (state.config.efm or {}).executable or "efm-langserver"
end

--- Apply a server config module's `efm` field: a LIST of per-filetype groups
--- `{ { filetypes = {"go"}, tools = {…} }, { filetypes = {"gomod"}, tools = {…} } }`. Each group
--- registers its tools for its own filetypes, so a formatter can run on one of a server's filetypes
--- but not another (gofumpt on `go`, not `gomod`). A one-language server is just a one-group list.
---@param efm { filetypes: string[], tools: table[] }[]  list of per-filetype groups
---@return nil
local function apply_efm(efm)
    for _, group in ipairs(efm) do
        M.setup_efm(group.filetypes, group.tools)
    end
end

--- Builds the EFM server config from all registered tool configurations.
--- When `root_dir` is given, per-project overrides (enabled/command) are applied.
--- This is the canonical EFM config source — no external efm.lua needed.
---@param root_dir string|nil
---@return table|nil
local function build_efm_lsp_config(root_dir)
    local efm_configs = state.efm_configs
    if not efm_configs or vim.tbl_isempty(efm_configs) then
        return nil
    end

    local project_mod = root_dir and project or nil
    local filetypes = {}
    local languages = {}
    local root_markers = { ".git" }

    for ft, lang_config in pairs(efm_configs) do
        local active_tools = {}
        for _, tool in ipairs(lang_config) do
            -- Always collect root markers regardless of enabled state.
            if tool.rootMarkers and type(tool.rootMarkers) == "table" then
                for _, marker in ipairs(tool.rootMarkers) do
                    if not vim.tbl_contains(root_markers, marker) then
                        table.insert(root_markers, marker)
                    end
                end
            end
            -- Apply project overrides when a root_dir is known.
            local override = (project_mod and root_dir and tool.server_name)
                    and project_mod.load_efm_tool(
                        root_dir --[[@as string]],
                        tool.server_name --[[@as string]]
                    )
                or {}
            if override.enabled ~= false then
                local t = vim.deepcopy(tool)
                if override.command then
                    if t.formatCommand then
                        t.formatCommand = override.command
                    end
                    if t.lintCommand then
                        t.lintCommand = override.command
                    end
                end
                table.insert(active_tools, t)
            end
        end
        if #active_tools > 0 then
            table.insert(filetypes, ft)
            languages[ft] = active_tools
        end
    end

    if #filetypes == 0 then
        return nil
    end

    return {
        name = "efm",
        cmd = { efm_executable() },
        filetypes = filetypes,
        init_options = {
            documentFormatting = true,
            documentRangeFormatting = true,
        },
        settings = {
            rootMarkers = root_markers,
            languages = languages,
        },
        on_attach = function(client, _)
            client.server_capabilities.documentFormattingProvider = true
            client.server_capabilities.documentRangeFormattingProvider = true
        end,
    }
end

-- ── Public API ─────────────────────────────────────────────────────────────────

--- Returns true when `server_name` has been disabled globally.
---@param server_name string
---@return boolean
M.is_server_disabled_globally = function(server_name)
    return state.disabled_servers[server_name] == true
end

--- Returns true when `server_name` has been disabled for `bufnr`.
---@param server_name string
---@param bufnr       integer
---@return boolean
M.is_server_disabled_for_buffer = function(server_name, bufnr)
    return state.disabled_for_buffer[bufnr] ~= nil and state.disabled_for_buffer[bufnr][server_name] == true
end

--- Returns true when `server_name` supports filetype `ft`.
---@param server_name string
---@param ft          string
---@return boolean
M.is_lsp_compatible_with_ft = function(server_name, ft)
    if not ft or ft == "" then
        return false
    end
    if server_name == "efm" then
        if state.efm_configs[ft] then
            return true
        end
        return vim.tbl_contains(state.efm_filetypes, ft)
    end
    local entry = state.languages[server_name]
    if not entry then
        return false
    end
    return vim.tbl_contains(entry.filetypes or {}, ft)
end

--- Returns all server names (including EFM when applicable) that declare
--- support for filetype `ft`.
---@param ft string
---@return string[]
M.get_compatible_lsp_for_ft = function(ft)
    if not ft or ft == "" then
        return {}
    end
    local result = {}
    for server_name, entry in pairs(state.languages) do
        if vim.tbl_contains(entry.filetypes or {}, ft) then
            table.insert(result, server_name)
        end
    end
    if vim.tbl_contains(state.efm_filetypes, ft) or state.efm_configs[ft] then
        table.insert(result, "efm")
    end
    return result
end

--- Runtime-register a language with the engine (the additive seam a plugin shipping its OWN
--- server uses, e.g. lvim-lang): merge its languages `entry` through the canonical
--- state.configure path (clean array replace, bin-alias rebuild, validation), append its
--- server-config `dir_prefix` to the live server_config_dirs array, and attach the server to
--- any already-open buffers of its filetypes. Symmetric with how lvim-lsp.setup injects
--- languages/server_config_dirs, but callable AFTER setup and without a re-run.
---@param name       string  server module key (also the require suffix <dir_prefix>.<name>)
---@param entry      LvimLspLanguageEntry  { filetypes, lsp = {}, formatters?, linters?, debuggers?, tools? }
---@param dir_prefix string  require prefix holding the server-config module
M.register_language = function(name, entry, dir_prefix)
    -- Merge the entry through the official path so bin_aliases/validation stay coherent.
    -- configure() merges partial config in place; `patch` is intentionally partial.
    ---@type table
    local patch = { languages = { [name] = entry } }
    state.configure(patch)
    -- Append the dir prefix to the LIVE array (never through configure — merge REPLACES arrays,
    -- which would drop the dirs lvim-lsp already injected).
    state.config.server_config_dirs = state.config.server_config_dirs or {}
    local dirs = state.config.server_config_dirs
    if not vim.tbl_contains(dirs, dir_prefix) then
        dirs[#dirs + 1] = dir_prefix
    end
    -- Attach to buffers already open in these filetypes (registration may happen after files load).
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(bufnr) and vim.tbl_contains(entry.filetypes or {}, vim.bo[bufnr].filetype) then
            M.ensure_lsp_for_buffer(name, bufnr)
        end
    end
end

--- Unregister a language server previously added by `register_language`: stop + detach any running
--- client, drop its `languages` entry so it stops auto-attaching, and clear its lifecycle caches. Used
--- when a provider is REPLACED (e.g. a user swaps a built-in lvim-lang provider for their own) so the
--- old server does not linger alongside the new one. A no-op for an unknown name.
---@param name string  the server module_key (as passed to register_language)
---@return nil
M.unregister_language = function(name)
    for _, client in ipairs(vim.lsp.get_clients()) do
        if client.name == name then
            for bufnr in pairs(client.attached_buffers or {}) do
                if vim.api.nvim_buf_is_valid(bufnr) then
                    M.safe_detach_client(bufnr, client.id)
                end
            end
            pcall(client.stop, client)
        end
    end
    state.languages[name] = nil -- live ref to config.languages → no longer offered / auto-attached
    state.clients_by_root[name] = nil
    state.start_attempts[name] = nil
    state.start_failed[name] = nil
end

-- Mason bin directory; only this is checked for tool presence so that tools
-- installed outside Mason (system packages, mise, pipx …) do not suppress the
-- install prompt offered by lvim-installer.
local mason_bin_dir = vim.fn.stdpath("data") .. "/mason/bin/"

--- Is dependency `dep` missing (not installed)?
--- Delegates to lvim-pkg (the single source of truth, transition-aware) when
--- available; otherwise falls back to the original Mason bin-dir check.
---@param dep string
---@return boolean
local function is_missing(dep)
    -- Permanently skip deps that don't exist in the Mason registry.
    if state.not_in_registry[dep] then
        return false
    end
    local ok, pkg = pcall(require, "lvim-pkg")
    if ok then
        return not pkg.is_installed("mason", dep)
    end
    local bin = state.bin_aliases[dep] or dep
    return vim.fn.executable(mason_bin_dir .. bin) ~= 1
end

--- Is EFM missing? A custom binary named in config.efm.executable that is already on PATH satisfies
--- the dependency (so it is NOT flagged); otherwise fall back to the Mason-package probe. Without this,
--- config.efm.executable was decorative — the engine hardcoded "efm-langserver" everywhere.
---@return boolean
local function efm_missing()
    if vim.fn.executable(efm_executable()) == 1 then
        return false
    end
    return is_missing("efm-langserver")
end

--- Resolve a tool's executable to a runnable path: PATH first, then lvim-pkg's managed bin
--- dir (where lvim-pkg links the tools it installs), then the legacy Mason bin dir. Returns
--- the resolved path, or nil when the binary is nowhere to be found.
---@param exe string
---@return string|nil
local function resolve_bin(exe)
    if not exe or exe == "" then
        return nil
    end
    if vim.fn.executable(exe) == 1 then
        return exe
    end
    local ok, pkg = pcall(require, "lvim-pkg")
    if ok and type(pkg.bin_dir) == "function" then
        local p = pkg.bin_dir() .. "/" .. exe
        if vim.fn.executable(p) == 1 then
            return p
        end
    end
    local legacy = mason_bin_dir .. exe
    if vim.fn.executable(legacy) == 1 then
        return legacy
    end
    return nil
end

--- Tools `server_name` needs that are not installed in Mason's bin directory.
--- Pure data (no UI, no install): used by ensure_lsp_for_buffer to decide whether
--- to start the server, and by lvim-ls.data to feed the unified install prompt.
---@param server_name string
---@return string[]  Missing dependency names (Mason package names)
M.missing_tools_for_server = function(server_name)
    local missing = {}
    if server_name == "efm" then
        if efm_missing() then
            missing[1] = efm_executable()
        end
        return missing
    end
    local ft_entry = state.languages[server_name]
    if not ft_entry then
        return missing
    end
    local function check_list(list)
        for _, tool in ipairs(list or {}) do
            local dep = type(tool) == "table" and tool[1] or tool
            if is_missing(dep) then
                table.insert(missing, dep)
            end
        end
    end
    check_list(ft_entry.lsp)
    check_list(ft_entry.formatters)
    check_list(ft_entry.linters)
    check_list(ft_entry.debuggers)
    -- Generic tools the filetype needs (compilers, runtimes, build/test helpers): install-only,
    -- reported like the rest so the installer offers them, but never started or wired to EFM.
    check_list(ft_entry.tools)
    -- EFM is needed when the server registers formatters or linters.
    if #(ft_entry.formatters or {}) > 0 or #(ft_entry.linters or {}) > 0 then
        if efm_missing() then
            table.insert(missing, efm_executable())
        end
    end
    return missing
end

--- Attaches (or starts) `server_name` for buffer `bufnr`.
--- Resolution order:
---   1. If a client for the same root_dir already exists, reuse it.
---   2. Otherwise load the server config via state.config.server_config_dirs,
---      resolve the project root, and start a new client.
---@param server_name string
---@param bufnr       integer
---@return integer|nil  Client id on success
M.ensure_lsp_for_buffer = function(server_name, bufnr)
    if preview_instance() then
        return nil
    end
    if not is_real_file_buffer(bufnr) then
        return nil
    end
    if M.is_server_disabled_globally(server_name) or M.is_server_disabled_for_buffer(server_name, bufnr) then
        return nil
    end
    local ft = vim.bo[bufnr].filetype
    if not M.is_lsp_compatible_with_ft(server_name, ft) then
        return nil
    end

    -- ── Fast path: already attached ───────────────────────────────────────────
    -- Hoisted above the root fs-walk and the per-tool executable() probes below: those
    -- run on every BufEnter otherwise, even when the client is already serving the buffer.
    for _, c in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
        if c.name == server_name then
            return c.id
        end
    end

    -- ── Early deps check from languages (no module load needed) ──────────────
    -- If any tool the server needs is missing, do not start it. lvim-installer
    -- offers the missing tools via the unified prompt; meanwhile register the
    -- server's EFM/DAP config so those can still start from already-installed tools.
    if server_name ~= "efm" then
        local missing = M.missing_tools_for_server(server_name)
        if #missing > 0 then
            if not state.installation_in_progress then
                for _, dir in ipairs(state.config.server_config_dirs) do
                    local ok, mod = pcall(require, dir .. "." .. server_name)
                    if ok and type(mod) == "table" then
                        if mod.efm then
                            apply_efm(mod.efm)
                        end
                        if mod.dap then
                            dap.setup(mod.dap)
                        end
                        break
                    end
                end
            end
            return nil
        end
    end

    -- ── Load server config ─────────────────────────────────────────────────────
    -- EFM is built internally; all others from config dirs.
    local mod
    if server_name == "efm" then
        local efm_cfg = build_efm_lsp_config(vim.uv.cwd() or vim.fn.getcwd())
        if not efm_cfg then
            return nil
        end
        mod = {
            lsp = {
                root_patterns = efm_cfg.settings.rootMarkers,
                config = efm_cfg,
            },
        }
        -- Ensure the EFM binary is available before trying to start it (the configured executable if
        -- it is on PATH, else the Mason package). When missing, lvim-installer offers it.
        if efm_missing() then
            return nil
        end
    else
        local ok
        for _, dir in ipairs(state.config.server_config_dirs) do
            ok, mod = pcall(require, dir .. "." .. server_name)
            if ok and type(mod) == "table" then
                break
            end
            mod = nil
        end
        if not mod then
            return nil
        end
    end

    if mod.efm then
        apply_efm(mod.efm)
    end
    if mod.dap then
        dap.setup(mod.dap)
    end
    if not mod.lsp or not mod.lsp.config then
        return nil
    end
    return M._start_server_for_buffer(server_name, bufnr, mod)
end

--- Internal: attach or start `server_name` for `bufnr` using an already-loaded `mod`.
--- Called both from the synchronous path in ensure_lsp_for_buffer and from
--- the async dependency-install callback.
---@param server_name string
---@param bufnr       integer
---@param mod         table  Already-loaded server config module
---@return integer|nil
--- The root finder for a marker list (exact names, globs, functions) — the seam tests use.
M._root_pattern = root_pattern

M._start_server_for_buffer = function(server_name, bufnr, mod)
    if preview_instance() then
        return nil
    end
    if not is_real_file_buffer(bufnr) then
        return nil
    end

    local fname = vim.api.nvim_buf_get_name(bufnr)
    local lsp = mod.lsp or {}
    local patterns = lsp.root_patterns or { ".git" }
    local finder = root_pattern(unpack(patterns))
    local root_dir = finder(fname) or vim.uv.cwd() or vim.fn.getcwd() --[[@as string]]
    debug(string.format("[%s] root_dir=%s buf=%d", server_name, root_dir, bufnr), vim.log.levels.DEBUG)

    if project.is_server_disabled(root_dir, server_name) then
        debug(string.format("[%s] disabled by project config at %s", server_name, root_dir), vim.log.levels.DEBUG)
        return nil
    end

    state.clients_by_root[server_name] = state.clients_by_root[server_name] or {}
    local client_id = state.clients_by_root[server_name][root_dir]

    if client_id then
        local client = vim.lsp.get_client_by_id(client_id)
        if client then
            if not is_client_attached_to_buffer(client_id, bufnr) then
                debug(
                    string.format("[%s] reusing client_id=%d, attaching to buf=%d", server_name, client_id, bufnr),
                    vim.log.levels.DEBUG
                )
                vim.lsp.buf_attach_client(bufnr, client_id)
                local lsp_cfg = mod.lsp and mod.lsp.config
                local srv_on_attach = type(lsp_cfg) == "table"
                        and type(lsp_cfg.on_attach) == "function"
                        and lsp_cfg.on_attach
                    or nil
                run_attach_hooks(client, bufnr, srv_on_attach)
            end
            return client_id
        end
    end

    -- Latched startup failure: this server already crashed BEFORE it initialized for this root
    -- (see the on_exit hook below). Stop auto-retrying it — otherwise every later attach trigger
    -- (each BufEnter back to the buffer, once the debounce window passes) re-spawns the doomed
    -- process and its "quit with exit code" error piles up in :messages. Cleared by an explicit
    -- restart, a tool reinstall, or a new session — the paths where the cause may have changed.
    local failed = state.start_failed[server_name]
    if failed and failed[root_dir] then
        debug(
            string.format("[%s] auto-start latched off (crashed on startup at %s)", server_name, root_dir),
            vim.log.levels.DEBUG
        )
        return nil
    end

    -- No live client for this (server, root). The attach triggers (FileType, BufEnter/BufReadPost,
    -- the startup sweep) can each land here within a few hundred ms; and a server that CRASHES on
    -- startup leaves no client behind, so without a guard every trigger spawns another doomed process
    -- and its error is reported once per spawn. Debounce: skip a re-spawn within start_debounce_ms of
    -- the last attempt for this exact (server, root). A healthy server is recorded in clients_by_root
    -- the instant vim.lsp.start returns, so later triggers take the reuse branch above and never reach
    -- here; only the no-client case is collapsed. (The latch above is the long-term guard; this is the
    -- sub-second one that covers the burst before the first crash is even detected.)
    local now = vim.uv.now()
    local attempts = state.start_attempts[server_name]
    if attempts and attempts[root_dir] and (now - attempts[root_dir]) < (state.config.start_debounce_ms or 4000) then
        debug(
            string.format("[%s] spawn debounced (root=%s, no live client)", server_name, root_dir),
            vim.log.levels.DEBUG
        )
        return nil
    end
    state.start_attempts[server_name] = attempts or {}
    state.start_attempts[server_name][root_dir] = now

    -- NOT the `A and B or C` idiom: when `lsp_config` is a function that returns nil/false, that idiom
    -- falls through to `vim.deepcopy(lsp_config)` and copies the FUNCTION itself, so `config` becomes a
    -- function and the `config.root_dir` below crashes with "index a function value". Resolve explicitly.
    local lsp_config = lsp.config
    local config
    if type(lsp_config) == "function" then
        config = lsp_config()
    else
        config = vim.deepcopy(lsp_config)
    end
    if type(config) ~= "table" then
        return nil
    end
    config.root_dir = root_dir

    -- Merge project-saved server settings (highest priority)
    local proj_data = project.load_server(root_dir, server_name)
    if proj_data and proj_data.settings and not vim.tbl_isempty(proj_data.settings) then
        config.settings = vim.tbl_deep_extend("force", config.settings or {}, proj_data.settings)
    end

    -- Guard: resolve the binary before spawning. Try PATH, then lvim-pkg's managed bin
    -- dir, then the legacy Mason bin dir (see resolve_bin).
    local exe = type(config.cmd) == "table" and config.cmd[1]
    if exe and vim.fn.executable(exe) ~= 1 then
        local resolved = resolve_bin(exe)
        if resolved then
            config.cmd = vim.list_extend({ resolved }, { unpack(config.cmd, 2) })
        else
            local msg = string.format("%s: '%s' not found in PATH, lvim-pkg or Mason bin", server_name, exe)
            notify(msg, vim.log.levels.WARN)
            debug(msg, vim.log.levels.WARN)
            return nil
        end
    end

    -- Start from the FULL (deep-copied) config so handlers / on_init / on_exit / cmd_env /
    -- flags / … survive — a field whitelist silently dropped them. Only override the fields
    -- we own (name, root_dir, on_attach). vim.lsp.start ignores keys it doesn't recognise.
    config.name = config.name or server_name
    config.root_dir = root_dir
    local server_on_attach = type(config.on_attach) == "function" and config.on_attach or nil
    config.on_attach = function(client, attached_bufnr)
        if attached_bufnr == bufnr then
            run_attach_hooks(client, attached_bufnr, server_on_attach)
        end
    end

    -- Track startup outcome to drive the failure latch, composing the server's own hooks. A server
    -- that reaches on_init is healthy → clear any latch/attempt marker. A client that EXITS with a
    -- non-zero code WITHOUT ever initializing crashed on startup → latch it off so it is not
    -- auto-respawned on the next trigger (and drop its stale id from clients_by_root).
    local initialized = false
    local server_on_init = type(config.on_init) == "function" and config.on_init or nil
    config.on_init = function(client, init_result)
        initialized = true
        if state.start_failed[server_name] then
            state.start_failed[server_name][root_dir] = nil
        end
        if state.start_attempts[server_name] then
            state.start_attempts[server_name][root_dir] = nil
        end
        if server_on_init then
            server_on_init(client, init_result)
        end
    end
    local server_on_exit = type(config.on_exit) == "function" and config.on_exit or nil
    config.on_exit = function(code, signal, exited_id)
        if not initialized and code ~= 0 then
            state.start_failed[server_name] = state.start_failed[server_name] or {}
            state.start_failed[server_name][root_dir] = true
        end
        local roots = state.clients_by_root[server_name]
        if roots and roots[root_dir] == exited_id then
            roots[root_dir] = nil
        end
        if server_on_exit then
            server_on_exit(code, signal, exited_id)
        end
    end
    local new_client_id = vim.lsp.start(config, { bufnr = bufnr })

    if new_client_id then
        state.clients_by_root[server_name][root_dir] = new_client_id
        debug(
            string.format("[%s] started client_id=%d root=%s", server_name, new_client_id, root_dir),
            vim.log.levels.INFO
        )
        return new_client_id
    end
    debug(string.format("[%s] vim.lsp.start returned nil (root=%s)", server_name, root_dir), vim.log.levels.WARN)
    return nil
end

--- Detaches `client_id` from `bufnr` after clearing document highlights.
---@param bufnr     integer
---@param client_id integer
---@return boolean
M.safe_detach_client = function(bufnr, client_id)
    if not bufnr or bufnr <= 0 or not vim.api.nvim_buf_is_valid(bufnr) then
        return false
    end
    local client = vim.lsp.get_client_by_id(client_id)
    if not client then
        return false
    end
    if is_client_attached_to_buffer(client_id, bufnr) then
        pcall(vim.lsp.buf.clear_references)
        pcall(vim.lsp.buf_detach_client, bufnr, client_id)
        return true
    end
    return false
end

--- Prune per-client bookkeeping after a client has fully exited: drop any stale ids from
--- clients_by_root and clear its one-shot attach-warning flag. Called from the LspDetach
--- handler once `get_client_by_id` no longer resolves the id.
---@param client_id integer
M.prune_client = function(client_id)
    attach_warned[client_id] = nil
    for _, roots in pairs(state.clients_by_root) do
        for root, id in pairs(roots) do
            if id == client_id then
                roots[root] = nil
            end
        end
    end
end

--- Adds `server_name` to the global disabled list and stops all running instances.
---@param server_name string
---@return boolean
M.disable_lsp_server_globally = function(server_name)
    state.disabled_servers[server_name] = true
    for _, client in ipairs(vim.lsp.get_clients()) do
        if client.name == server_name then
            for bufnr in pairs(client.attached_buffers or {}) do
                if vim.api.nvim_buf_is_valid(bufnr) then
                    M.safe_detach_client(bufnr, client.id)
                end
            end
            pcall(client.stop, client)
        end
    end
    return true
end

--- Disables `server_name` for a single buffer and detaches it immediately.
---@param server_name string
---@param bufnr       integer
---@return boolean
M.disable_lsp_server_for_buffer = function(server_name, bufnr)
    if not state.disabled_for_buffer[bufnr] then
        state.disabled_for_buffer[bufnr] = {}
    end
    state.disabled_for_buffer[bufnr][server_name] = true
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
        if client.name == server_name then
            M.safe_detach_client(bufnr, client.id)
            break
        end
    end
    return true
end

--- Re-enables `server_name` globally (removes from the disabled list).
--- Does NOT automatically re-attach; callers trigger that separately.
---@param server_name string
---@return boolean
M.enable_lsp_server_globally = function(server_name)
    state.disabled_servers[server_name] = nil
    return true
end

--- Re-enables `server_name` for `bufnr` and immediately re-attaches it when possible.
---@param server_name string
---@param bufnr       integer
---@return boolean
M.enable_lsp_server_for_buffer = function(server_name, bufnr)
    if state.disabled_for_buffer[bufnr] then
        state.disabled_for_buffer[bufnr][server_name] = nil
    end
    if M.is_server_disabled_globally(server_name) then
        return false
    end
    local ft = vim.bo[bufnr].filetype
    if ft and ft ~= "" and M.is_lsp_compatible_with_ft(server_name, ft) and is_real_file_buffer(bufnr) then
        local already_attached = false
        for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
            if client.name == server_name then
                already_attached = true
                break
            end
        end
        if not already_attached then
            M.ensure_lsp_for_buffer(server_name, bufnr)
        end
    end
    return true
end

--- Starts `server_name` by finding a compatible open buffer.
--- When `force` is true, also attaches to every other compatible buffer.
---@param server_name string
---@param force       boolean
---@return integer|nil
M.start_language_server = function(server_name, force)
    if preview_instance() then
        return nil
    end
    if state.installation_in_progress then
        return nil
    end
    if not force and M.is_server_disabled_globally(server_name) then
        return nil
    end

    local function find_compatible_buf()
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if is_real_file_buffer(buf) then
                local buf_ft = vim.bo[buf].filetype
                if buf_ft ~= "" and M.is_lsp_compatible_with_ft(server_name, buf_ft) then
                    return buf, buf_ft
                end
            end
        end
        return nil, nil
    end

    local _cur = vim.api.nvim_get_current_buf()
    ---@type integer?
    local bufnr = _cur
    ---@type string?
    local ft = vim.bo[_cur].filetype
    if not bufnr or not is_real_file_buffer(bufnr) or not M.is_lsp_compatible_with_ft(server_name, ft or "") then
        bufnr, ft = find_compatible_buf()
        if not bufnr or not is_real_file_buffer(bufnr) or not M.is_lsp_compatible_with_ft(server_name, ft or "") then
            if not force then
                return nil
            end
            bufnr = nil
        end
    end
    if not bufnr or not is_real_file_buffer(bufnr) then
        return nil
    end

    local client_id = M.ensure_lsp_for_buffer(server_name, bufnr)

    if force and client_id then
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            if buf ~= bufnr and is_real_file_buffer(buf) then
                local buf_ft = vim.bo[buf].filetype
                if buf_ft ~= "" and M.is_lsp_compatible_with_ft(server_name, buf_ft) then
                    if not M.is_server_disabled_for_buffer(server_name, buf) then
                        -- Per-root reuse + hook wiring, NOT a raw cross-root buf_attach_client:
                        -- attaching one client to a differently-rooted buffer skipped on_attach /
                        -- feature setup and left that buffer's own root client to spawn later
                        -- (two efm clients → duplicated diagnostics / double formatting).
                        M.ensure_lsp_for_buffer(server_name, buf)
                    end
                end
            end
        end
    end
    return client_id
end

--- Convenience wrapper: starts `server_name` for the current buffer.
---@param server_name string
---@return integer|nil
M.lsp_enable = function(server_name)
    return M.ensure_lsp_for_buffer(server_name, vim.api.nvim_get_current_buf())
end

--- Restarts `server_name`: stops every running instance and re-attaches it to the buffers
--- it was serving (after a short delay so the old clients fully exit first). Falls back to a
--- fresh start via a compatible buffer when the server had none attached.
---@param server_name string
---@return boolean
M.restart_server = function(server_name)
    local bufs = {}
    for _, client in ipairs(vim.lsp.get_clients()) do
        if client.name == server_name then
            for bufnr in pairs(client.attached_buffers or {}) do
                if vim.api.nvim_buf_is_valid(bufnr) then
                    bufs[bufnr] = true
                end
            end
            pcall(client.stop, client)
        end
    end
    -- Drop the cached per-root client ids so ensure_* starts fresh ones, and the spawn-debounce +
    -- startup-failure latches so this EXPLICIT restart is never suppressed (even right after a crash —
    -- the user may have just fixed the cause, e.g. installed a newer JVM for jdtls).
    state.clients_by_root[server_name] = nil
    state.start_attempts[server_name] = nil
    state.start_failed[server_name] = nil
    vim.defer_fn(function()
        local any = false
        for bufnr in pairs(bufs) do
            if vim.api.nvim_buf_is_valid(bufnr) then
                M.ensure_lsp_for_buffer(server_name, bufnr)
                any = true
            end
        end
        if not any then
            M.start_language_server(server_name, false)
        end
    end, 200)
    return true
end

--- Stops all LSP clients whose root_dir is outside the current working directory.
--- Called on DirChanged to clean up stale servers from the previous project.
---@return integer  Number of servers scheduled to stop
M.stop_servers_for_old_project = function()
    local current_dir = vim.uv.cwd() or vim.fn.getcwd()
    local stopped_count = 0
    for _, client in ipairs(vim.lsp.get_clients()) do
        if client.config and client.config.root_dir then
            local client_root
            if type(client.config.root_dir) == "function" then
                goto continue
            else
                client_root = tostring(client.config.root_dir)
            end
            if client_root ~= current_dir and not vim.startswith(client_root, current_dir .. "/") then
                local cid = client.id
                vim.schedule(function()
                    local c = vim.lsp.get_client_by_id(cid)
                    if c then
                        pcall(c.stop, c)
                    end
                end)
                stopped_count = stopped_count + 1
            end
        end
        ::continue::
    end
    if stopped_count > 0 then
        local msg = string.format("Stopped %d LSP server(s) from other projects.", stopped_count)
        notify(msg, vim.log.levels.INFO)
        debug(msg, vim.log.levels.INFO)
    end
    return stopped_count
end

-- ── EFM management ────────────────────────────────────────────────────────────

---@type uv.uv_timer_t|nil
local efm_restart_timer = nil
local efm_restart_delay = 100
---@type boolean
local efm_setup_in_progress = false

--- Merges `tools_config` into `state.efm_configs` for each filetype in
--- `filetypes`, deduplicating by `server_name`, then restarts EFM.
---@param filetypes    string[]
---@param tools_config table[]
M.setup_efm = function(filetypes, tools_config)
    if efm_setup_in_progress then
        vim.defer_fn(function()
            M.setup_efm(filetypes, tools_config)
        end, 100)
        return
    end
    efm_setup_in_progress = true

    local changed = false
    for _, ft in ipairs(filetypes) do
        state.efm_configs[ft] = state.efm_configs[ft] or {}
        local existing = {}
        for _, tool in ipairs(state.efm_configs[ft]) do
            if tool.server_name then
                existing[tool.server_name] = true
            end
        end
        for _, tool in ipairs(tools_config) do
            if tool.server_name and not existing[tool.server_name] then
                table.insert(state.efm_configs[ft], tool)
                existing[tool.server_name] = true
                changed = true
            end
        end
    end

    if not changed then
        efm_setup_in_progress = false
        return
    end

    vim.schedule(function()
        if efm_restart_timer then
            efm_restart_timer:stop()
            efm_restart_timer:close()
            efm_restart_timer = nil
        end
        efm_restart_timer = vim.uv.new_timer()
        if not efm_restart_timer then
            -- Never leave the busy flag stuck true: every later setup_efm would otherwise
            -- re-defer itself forever and EFM registration would wedge permanently.
            efm_setup_in_progress = false
            return
        end
        efm_restart_timer:start(
            efm_restart_delay,
            0,
            vim.schedule_wrap(function()
                if efm_restart_timer then
                    efm_restart_timer:stop()
                    efm_restart_timer:close()
                    efm_restart_timer = nil
                end
                local efm_running = false
                for _, client in ipairs(vim.lsp.get_clients()) do
                    if client.name == "efm" then
                        efm_running = true
                        pcall(client.stop, client)
                        break
                    end
                end
                vim.defer_fn(function()
                    -- pcall so a throw in the start path can't leave the busy flag stuck true.
                    pcall(M.start_language_server, "efm", true)
                    efm_setup_in_progress = false
                end, efm_running and 200 or 0)
            end)
        )
    end)
end

--- Tracks Mason installation status.
--- Transitioning true → false triggers auto-start of newly-available servers
--- and re-attaches them to all open file buffers.
---@param status boolean
M.set_installation_status = function(status)
    local previous = state.installation_in_progress
    state.installation_in_progress = status

    if status == false and previous == true then
        -- An install just changed the toolchain, so clear the startup-failure + debounce latches:
        -- a server that crashed for a missing/old tool deserves a fresh attempt now that packages
        -- landed (otherwise the latch below would skip the very re-ensure this block performs).
        state.start_failed = {}
        state.start_attempts = {}
        -- Re-run ensure_lsp_for_buffer for every open buffer.
        -- The dep check inside will correctly start servers whose tools are now
        -- installed, without guessing binary names from server identifiers.
        vim.defer_fn(function()
            for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
                if is_real_file_buffer(bufnr) then
                    local ft = vim.bo[bufnr].filetype
                    if ft and ft ~= "" then
                        local servers = M.get_compatible_lsp_for_ft(ft)
                        for _, server_name in ipairs(servers) do
                            if not M.is_server_disabled_globally(server_name) then
                                M.ensure_lsp_for_buffer(server_name, bufnr)
                            end
                        end
                    end
                end
            end
        end, 1000)
    end
end

return M
