-- Async Azure CLI runner + org/project context resolution.
local util = require("ado.util")

local M = {}

M.state_file = vim.fn.stdpath("state") .. "/ado.json"

---@class ado.Context
---@field org string|nil
---@field project string|nil
---@field repo string|nil
---@field source string -- "vim.g" | "git" | "state" | "none"

local ctx_cache = nil ---@type ado.Context|nil
local ctx_cwd = nil

function M.invalidate_context()
	ctx_cache = nil
	ctx_cwd = nil
end

--- Normalize an org value (name or URL) to a trailing-slash-free URL.
---@param org string|nil
---@return string|nil
function M.normalize_org(org)
	if org == nil then
		return nil
	end
	org = org:gsub("^%s+", ""):gsub("%s+$", "")
	if org == "" then
		return nil
	end
	if not org:match("^https?://") then
		org = "https://dev.azure.com/" .. org
	end
	return (org:gsub("/+$", ""))
end

local function read_state()
	local f = io.open(M.state_file, "r")
	if not f then
		return nil
	end
	local content = f:read("*a")
	f:close()
	local ok, data = pcall(vim.json.decode, content)
	if ok and type(data) == "table" then
		return data
	end
	return nil
end

--- Read the azure-devops extension's own config (~/.azure/azuredevops/config,
--- INI format) for its organization/project defaults. Only the keys we care
--- about are read; anything else in the file is ignored.
local function read_az_defaults()
	local path = vim.fn.expand("~/.azure/azuredevops/config")
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local content = f:read("*a")
	f:close()
	local defaults = {}
	for line in content:gmatch("[^\r\n]+") do
		local key, value = line:match("^%s*([%w_-]+)%s*=%s*(.*)$")
		if key then
			value = value:gsub("^%s+", ""):gsub("%s+$", ""):gsub('^"(.-)"$', "%1"):gsub("^'(.-)'$", "%1")
			defaults[key:lower()] = value
		end
	end
	if defaults.organization or defaults.project then
		return defaults
	end
	return nil
end

--- Persist org/project defaults for use outside Azure DevOps git repos.
function M.save_state(tbl)
	local dir = vim.fn.fnamemodify(M.state_file, ":h")
	if vim.fn.isdirectory(dir) == 0 then
		vim.fn.mkdir(dir, "p")
	end
	local f = io.open(M.state_file, "w")
	if not f then
		vim.notify("ado: cannot write " .. M.state_file, vim.log.levels.ERROR)
		return false
	end
	f:write(vim.json.encode(tbl or {}))
	f:close()
	M.invalidate_context()
	return true
end

--- Effective context, resolved once per working directory:
--- vim.g overrides > Azure DevOps git remote > state file.
---@return ado.Context
function M.context()
	local cwd = vim.fn.getcwd()
	if ctx_cache and cwd == ctx_cwd then
		return ctx_cache
	end
	ctx_cwd = cwd
	ctx_cache = M._resolve_context()
	return ctx_cache
end

function M._resolve_context()
	-- 1. explicit vim.g overrides
	if vim.g.ado_org or vim.g.ado_project then
		return { org = M.normalize_org(vim.g.ado_org), project = vim.g.ado_project, source = "vim.g" }
	end
	-- 2. Azure DevOps remote of the current repository (per-repo context)
	local git = require("ado.git")
	local parsed = git.parse_ado_remote(git.origin_url())
	if parsed then
		return { org = parsed.org, project = parsed.project, repo = parsed.repo, source = "git" }
	end
	-- 3. the az CLI's own defaults (azure-devops extension config)
	local az_defaults = read_az_defaults()
	if az_defaults then
		return { org = M.normalize_org(az_defaults.organization), project = az_defaults.project, source = "az-defaults" }
	end
	-- 4. state file written by :AdoConfigure
	local st = read_state()
	if st and (st.org or st.project) then
		return { org = M.normalize_org(st.org), project = st.project, source = "state" }
	end
	return { source = "none" }
end

--- Notify and return false when required context fields are missing.
---@param fields string[]|nil defaults to {"org", "project"}
---@return boolean
function M.ensure_context(fields)
	local ctx = M.context()
	local missing = {}
	for _, f in ipairs(fields or { "org", "project" }) do
		if not ctx[f] then
			missing[#missing + 1] = f
		end
	end
	if #missing > 0 then
		vim.notify(
			"ado: missing context (" .. table.concat(missing, ", ") .. ") — run :AdoConfigure or open an Azure DevOps git repo",
			vim.log.levels.WARN
		)
		return false
	end
	return true
end

local function decode_output(s)
	s = s:gsub("^%s+", ""):gsub("%s+$", "")
	-- the azure-devops extension prints WARNING lines to stdout outside ADO
	-- git repos; drop them so the JSON payload still parses
	s = s:gsub("^[ \t]*WARNING[^\n]*\n", ""):gsub("^[ \t]+$", "")
	if s == "" then
		return {}
	end
	local ok, data = pcall(vim.json.decode, s)
	if not ok then
		vim.notify("ado: could not parse az JSON output", vim.log.levels.WARN)
		return nil
	end
	return data
end

local function normalize_error(stderr, stdout, code)
	local text = ((stderr and stderr ~= "" and stderr) or stdout or ""):gsub("\r", "")
	local lines = {}
	for line in text:gmatch("[^\n]+") do
		line = line:gsub("^%s+", ""):gsub("%s+$", "")
		if line ~= "" and not line:match("^WARNING:") then
			lines[#lines + 1] = line
		end
	end
	local msg = util.truncate(table.concat(lines, "\n"), 600)
	if msg == "" then
		msg = "az exited with code " .. tostring(code)
	end
	return "ado: " .. msg
end

--- Run an az command asynchronously; never blocks the UI.
---@param args string[] arguments after "az"
---@param opts? { cwd?: string, no_context?: boolean, no_project?: boolean, on_success?: fun(data: any), on_error?: fun(msg: string) }
function M.run(args, opts)
	opts = opts or {}
	if vim.fn.executable("az") ~= 1 then
		local msg = "ado: Azure CLI (az) not found on PATH"
		if opts.on_error then
			opts.on_error(msg)
		else
			vim.notify(msg, vim.log.levels.ERROR)
		end
		return
	end

	local cmd = { "az" }
	vim.list_extend(cmd, args)

	if not opts.no_context then
		local ctx = M.context()
		if ctx.org then
			cmd[#cmd + 1] = "--org"
			cmd[#cmd + 1] = ctx.org
		end
		if ctx.project and not opts.no_project then
			cmd[#cmd + 1] = "--project"
			cmd[#cmd + 1] = ctx.project
		end
	end

	vim.system(cmd, { cwd = opts.cwd, text = true }, function(obj)
		vim.schedule(function()
			if obj.code == 0 then
				local data = decode_output(obj.stdout or "")
				if opts.on_success then
					local ok, err = pcall(opts.on_success, data)
					if not ok then
						vim.notify("ado: callback error: " .. tostring(err), vim.log.levels.ERROR)
					end
				end
			else
				local msg = normalize_error(obj.stderr, obj.stdout, obj.code)
				if opts.on_error then
					opts.on_error(msg)
				else
					vim.notify(msg, vim.log.levels.ERROR)
				end
			end
		end)
	end)
end

return M