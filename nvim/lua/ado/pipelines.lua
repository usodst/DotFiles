-- Azure Pipelines commands, including :AdoPipelineAudit.
local cache = require("ado.cache")
local client = require("ado.client")
local ui = require("ado.ui")
local util = require("ado.util")

local M = {}

local function project_key()
	local ctx = client.context()
	return ctx.project or "*"
end

--- Cached pipeline list for the current project; fetches when stale.
---@param cb fun(list: table[])
function M.ensure_list(cb)
	local data = cache.get("pipelines", project_key())
	if data then
		cb(data)
		return
	end
	client.run({ "pipelines", "list" }, {
		on_success = function(list)
			list = list or {}
			cache.set("pipelines", project_key(), list)
			cb(list)
		end,
	})
end

local function pipeline_line(p)
	local parts = { p.name or "?" }
	local folder = p.folder
	if folder and folder ~= "" and folder ~= "\\" then
		parts[#parts + 1] = "[" .. folder .. "]"
	end
	if p.defaultBranch then
		parts[#parts + 1] = "(branch: " .. tostring(p.defaultBranch):gsub("^refs/heads/", "") .. ")"
	end
	return table.concat(parts, "  ")
end

--- Resolve a pipeline by name (exact, case-insensitive) or numeric id.
---@return table|nil pipeline, string|nil err
local function resolve_pipeline(list, target)
	if target:match("^%d+$") then
		for _, p in ipairs(list) do
			if tostring(p.id) == target then
				return p
			end
		end
	end
	local lower = target:lower()
	for _, p in ipairs(list) do
		if (p.name or ""):lower() == lower then
			return p
		end
	end
	local matches = {}
	for _, p in ipairs(list) do
		if (p.name or ""):lower():find(lower, 1, true) then
			matches[#matches + 1] = p
		end
	end
	if #matches == 1 then
		return matches[1]
	end
	if #matches > 1 then
		local names = {}
		for _, p in ipairs(matches) do
			names[#names + 1] = p.name or "?"
		end
		return nil, "ambiguous pipeline name; matches: " .. table.concat(names, ", ")
	end
	return nil, "no pipeline matching '" .. target .. "'"
end

--- Strip a leading refs/heads/ from a branch name.
local function strip_refs(branch)
	return tostring(branch or ""):gsub("^refs/heads/", "")
end

--- Trim whitespace and matching surrounding quotes from a YAML value.
local function clean_yaml_value(s)
	s = s:gsub("^%s+", ""):gsub("%s+$", "")
	s = s:gsub('^"(.-)"$', "%1")
	s = s:gsub("^'(.-)'$", "%1")
	return s
end

--- Best-effort parse of a top-level YAML `parameters:` block.
--- Returns an array of { name, display, type, default, default_list?, values },
--- or nil when no parsable block exists. Deliberately lenient: anything unusual
--- degrades to fewer/looser entries, and callers fall back to free-form input on
--- nil. Block-form defaults (`default:` followed by deeper-indented lines) land
--- in `default_list` as raw item lines.
local function parse_yaml_parameters(yaml)
	if type(yaml) ~= "string" then
		return nil
	end
	local lines = {}
	for line in (yaml:gsub("\r\n?", "\n")):gmatch("([^\n]*)\n") do
		lines[#lines + 1] = line
	end
	local start_idx
	for i, line in ipairs(lines) do
		if line:match("^parameters:") then
			start_idx = i
			break
		end
	end
	if not start_idx then
		return {} -- a YAML pipeline without a parameters block: zero params
	end
	local params = {}
	local cur
	local in_values = false
	local entry_indent -- dash indent of parameter entries; nested "- name:" lines are deeper
	local default_indent -- indent of a `default:` key whose block value is being collected
	for i = start_idx + 1, #lines do
		local line = lines[i]
		local text = line:gsub("^%s+", ""):gsub("%s+$", "")
		if text == "" or text:match("^#") then
			-- blank line or comment: keep scanning
		else
			local indent = #(line:match("^ *"))
			if indent == 0 and not text:match("^-") then
				break -- next top-level key: the parameters block ended
			end
			local collected = false
			if default_indent then
				if indent > default_indent or (indent == default_indent and text:match("^%-")) then
					-- continuation of a block-form `default:` value: its list
					-- items / mapping lines sit at (or deeper than) the key
					cur.default_list = cur.default_list or {}
					cur.default_list[#cur.default_list + 1] = text
					collected = true
				else
					default_indent = nil
				end
			end
			if not collected then
				local m = text:match("^-%s+name:%s*(.+)$")
				if m and (entry_indent == nil or indent <= entry_indent) then
					-- a new parameter entry; nested "- name:" mappings (e.g. inside
					-- an object-typed `default:`) are indented deeper, not entries
					if entry_indent == nil then
						entry_indent = indent
					end
					cur = { name = clean_yaml_value(m) }
					params[#params + 1] = cur
					in_values = false
				elseif in_values and text:match("^-%s+") then
					-- a item of the current parameter's `values:` list
					cur.values = cur.values or {}
					cur.values[#cur.values + 1] = clean_yaml_value(text:match("^-%s+(.+)$"))
				elseif cur then
					in_values = false
					local key, val = text:match("^([%w_]+):%s*(.*)$")
					if key then
						if key == "displayName" then
							cur.display = clean_yaml_value(val)
						elseif key == "type" then
							cur.type = clean_yaml_value(val)
						elseif key == "default" then
							cur.default = clean_yaml_value(val)
							if val == "" then
								-- block-form value: collect the deeper-indented lines that follow
								default_indent = indent
							end
						elseif key == "values" then
							cur.values = {}
							if val == "" then
								in_values = true
							else
								-- tolerate inline flow style: values: [a, b]
								val = val:gsub("^%[", ""):gsub("%]$", "")
								for item in val:gmatch("[^,]+") do
									cur.values[#cur.values + 1] = clean_yaml_value(item)
								end
							end
						end
					end
				end
			end
		end
	end
	return params
end

--- Minimal JSON string escaping (values are single-line raw YAML scalars).
local function json_string(s)
	s = s:gsub("\\", "\\\\"):gsub('"', '\\"')
	return '"' .. s .. '"'
end

--- Encode a block-form `default:` value (raw collected lines) as compact JSON
--- for prompt prefill: dashed items become a JSON array (each "key: value" item
--- becomes an object), undashed items are merged as a single JSON object.
--- Returns nil when undashed items don't all parse as "key: value" pairs.
local function encode_default_list(items)
	local is_list = false
	for _, it in ipairs(items) do
		if it:match("^%-") then
			is_list = true
			break
		end
	end
	local function scalar(s)
		return json_string(clean_yaml_value(s))
	end
	if is_list then
		local parts = {}
		for _, it in ipairs(items) do
			local body = it:gsub("^%-+%s*", "")
			local key, val = body:match("^([%w_.%-]+)%s*:%s*(.*)$")
			if key then
				parts[#parts + 1] = "{" .. json_string(key) .. ":" .. scalar(val) .. "}"
			else
				parts[#parts + 1] = scalar(body)
			end
		end
		return "[" .. table.concat(parts, ",") .. "]"
	end
	local parts = {}
	for _, it in ipairs(items) do
		local key, val = it:match("^([%w_.%-]+)%s*:%s*(.*)$")
		if not key then
			return nil
		end
		parts[#parts + 1] = json_string(key) .. ":" .. scalar(val)
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

--- Fetch a pipeline's YAML source from its repository (nil on any failure).
---@param p table pipeline object
---@param branch string|nil branch to read from (nil/empty = pipeline default)
---@param cb fun(yaml: string|nil)
local function fetch_pipeline_yaml(p, branch, cb)
	local ctx = client.context()
	if not ctx or not ctx.project then
		cb(nil)
		return
	end
	client.run({ "pipelines", "show", "--id", tostring(p.id) }, {
		on_success = function(def)
			local process = type(def) == "table" and def.process or nil
			local repo = type(def) == "table" and def.repository or nil
			local yaml_path = type(process) == "table" and process.yamlFilename or nil
			local repo_id = type(repo) == "table" and repo.id or nil
			if not yaml_path or yaml_path == "" or not repo_id then
				cb(nil)
				return
			end
			local version = strip_refs(repo.defaultBranch)
			if branch and branch ~= "" then
				version = branch
			end
			local args = {
				"devops", "invoke", "--area", "git", "--resource", "items",
				"--route-parameters", "project=" .. ctx.project, "repositoryId=" .. tostring(repo_id),
				"--query-parameters",
				"path=/" .. yaml_path,
				"versionType=Branch",
				"includeContent=true",
			}
			if version and version ~= "" then
				args[#args + 1] = "version=" .. version
			end
			args[#args + 1] = "--api-version"
			args[#args + 1] = "7.1"
			client.run(args, {
				no_project = true, -- invoke takes --org but not --project
				on_success = function(data)
					cb(type(data) == "table" and data.content or nil)
				end,
				on_error = function()
					cb(nil)
				end,
			})
		end,
		on_error = function()
			cb(nil)
		end,
	})
end

--- Runtime parameters for a pipeline, discovered from its YAML (cached).
--- cb(params: table[]|nil) -- nil means discovery failed; caller falls back.
function M.ensure_params(p, branch, cb)
	local key = project_key() .. ":" .. tostring(p.id) .. "@" .. (branch or "")
	local cached = cache.get("pipeparams", key)
	if cached then
		cb(cached)
		return
	end
	fetch_pipeline_yaml(p, branch, function(yaml)
		local params = parse_yaml_parameters(yaml)
		if params then
			cache.set("pipeparams", key, params)
		end
		cb(params)
	end)
end

--- Final confirmation gate before a run is queued: shows the pipeline, branch,
--- and every parameter value that will be sent. y/<CR> queues the run, n
--- re-enters the parameter prompts, q/<Esc> cancels. params is the discovered
--- parameter schema (nil when discovery failed) so "n" can restart the prompts.
local function confirm_and_queue(p, branch, params_str, params)
	local lines = {}
	lines[#lines + 1] = "Pipeline: " .. (p.name or "?")
	lines[#lines + 1] = "Branch:   " .. ((branch and branch ~= "") and branch or "(pipeline default)")
	lines[#lines + 1] = ""
	local entries = {}
	for pair in (params_str or ""):gmatch("%S+") do
		entries[#entries + 1] = pair
	end
	if #entries > 0 then
		lines[#lines + 1] = "Parameters:"
		for _, pair in ipairs(entries) do
			lines[#lines + 1] = "  " .. pair
		end
	else
		lines[#lines + 1] = "(no parameters)"
	end
	lines[#lines + 1] = ""
	lines[#lines + 1] = "y/CR: queue run · n: re-enter parameters · q/Esc: cancel"

	local win
	local function close()
		if win and vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end
	_, win = ui.float("Confirm run: " .. (p.name or ""), lines, {
		keymaps = {
			["y"] = function()
				close()
				M.queue(p, branch, params_str)
			end,
			["<CR>"] = function()
				close()
				M.queue(p, branch, params_str)
			end,
			["n"] = function()
				close()
				M.prompt_params(p, branch, params)
			end,
		},
	})
end

--- Prompt for each discovered runtime parameter, then confirm before queueing.
--- params == nil means discovery failed → single free-form prompt instead.
--- Parameters whose YAML default is a block-form list are pre-filled with the
--- default serialized as compact JSON.
function M.prompt_params(p, branch, params)
	if params == nil then
		vim.ui.input({ prompt = "Parameters (name=value pairs, empty to skip): " }, function(text)
			if text == nil then
				return
			end
			confirm_and_queue(p, branch, text, nil)
		end)
		return
	end
	if #params == 0 then
		confirm_and_queue(p, branch, nil, params)
		return
	end
	local values = {}
	local function step(i)
		if i > #params then
			confirm_and_queue(p, branch, table.concat(values, " "), params)
			return
		end
		local pd = params[i]
		local label = (pd.display and pd.display ~= "" and pd.display) or pd.name
		if pd.values and #pd.values > 0 then
			vim.ui.select(pd.values, { prompt = label .. ":" }, function(choice)
				if choice == nil then
					return
				end
				values[#values + 1] = pd.name .. "=" .. choice
				step(i + 1)
			end)
		else
			local def
			if pd.default_list and #pd.default_list > 0 then
				-- block-form default (list/mapping): prefill as compact JSON
				def = encode_default_list(pd.default_list)
			end
			if def == nil then
				def = pd.default ~= nil and tostring(pd.default) or ""
			end
			vim.ui.input({ prompt = label .. ": ", default = def }, function(text)
				if text == nil then
					return
				end
				values[#values + 1] = pd.name .. "=" .. text
				step(i + 1)
			end)
		end
	end
	step(1)
end

--- Interactive run: branch prompt (defaults to the current git branch), then
--- one prompt per discovered runtime parameter.
function M.run_interactive(p, branch_arg)
	local git = require("ado.git")
	local current = git.current_branch()
	if current == nil or current == "HEAD" then
		current = nil
	end
	local default_branch = branch_arg or current or strip_refs(p.defaultBranch) or ""
	vim.ui.input({ prompt = "Branch: ", default = default_branch }, function(branch)
		if branch == nil then
			return
		end
		branch = branch:gsub("^%s+", ""):gsub("%s+$", "")
		M.ensure_params(p, branch, function(params)
			M.prompt_params(p, branch, params)
		end)
	end)
end

--- Queue a run for a resolved pipeline.
---@param p table pipeline object
---@param branch string|nil
---@param params string|nil space-separated "name=value" parameter pairs
function M.queue(p, branch, params)
	local az_args = { "pipelines", "run", "--id", tostring(p.id) }
	if branch and branch ~= "" then
		-- The --parameters code path sends the branch to the API verbatim,
		-- so normalize to a full ref here (matches az's own behavior otherwise).
		if not branch:match("^refs/") then
			branch = "refs/heads/" .. branch
		end
		az_args[#az_args + 1] = "--branch"
		az_args[#az_args + 1] = branch
	end
	if params and params ~= "" then
		az_args[#az_args + 1] = "--parameters"
		-- az expects each "name=value" pair as its own argv token
		for pair in params:gmatch("%S+") do
			az_args[#az_args + 1] = pair
		end
	end
	client.run(az_args, {
		on_success = function()
			vim.notify("ado: queued '" .. (p.name or tostring(p.id)) .. "'", vim.log.levels.INFO)
		end,
	})
end

function M.project_build_url()
	local ctx = client.context()
	return string.format("https://dev.azure.com/%s/%s/_build",
		util.org_name(ctx.org) or "", util.urlencode(ctx.project or ""))
end

function M.pipeline_url(p)
	local ctx = client.context()
	return string.format("https://dev.azure.com/%s/%s/_build?definitionId=%s",
		util.org_name(ctx.org) or "", util.urlencode(ctx.project or ""), tostring(p.id))
end

function M.build_url(b)
	local ctx = client.context()
	return string.format("https://dev.azure.com/%s/%s/_build/results?buildId=%s",
		util.org_name(ctx.org) or "", util.urlencode(ctx.project or ""), tostring(b.id))
end

--- :AdoPipelines [filter]
function M.cmd_list(args)
	if not client.ensure_context({ "project" }) then
		return
	end
	local filter = table.concat(args, " "):gsub("^%s+", ""):gsub("%s+$", "")
	M.ensure_list(function(list)
		if #list == 0 then
			vim.notify("ado: no pipelines in this project", vim.log.levels.WARN)
			return
		end
		local items = {}
		for _, p in ipairs(list) do
			local line = pipeline_line(p)
			if filter == "" or line:lower():find(filter:lower(), 1, true) then
				items[#items + 1] = { text = line, pipeline = p }
			end
		end
		if #items == 0 then
			vim.notify("ado: no pipelines match '" .. filter .. "'", vim.log.levels.WARN)
			return
		end
		ui.pick({
			prompt = "Pipelines  (CR: details · C-r: run · C-o: open in browser)",
			items = items,
			on_choice = function(item)
				M.show(item.pipeline)
			end,
			actions = {
				["<C-r>"] = function(item)
					M.run_interactive(item.pipeline, nil)
				end,
				["<C-o>"] = function(item)
					vim.ui.open(M.pipeline_url(item.pipeline))
				end,
			},
		})
	end)
end

--- :AdoPipelineRun <name|id> [branch]
function M.cmd_run(args)
	if #args == 0 then
		vim.notify("usage: :AdoPipelineRun <name|id> [branch]", vim.log.levels.WARN)
		return
	end
	if not client.ensure_context({ "project" }) then
		return
	end
	M.ensure_list(function(list)
		local p, err = resolve_pipeline(list, args[1])
		if not p then
			vim.notify("ado: " .. err, vim.log.levels.ERROR)
			return
		end
		M.run_interactive(p, args[2])
	end)
end

--- :AdoPipelineShow <name|id>
function M.cmd_show(args)
	if #args == 0 then
		vim.notify("usage: :AdoPipelineShow <name|id>", vim.log.levels.WARN)
		return
	end
	if not client.ensure_context({ "project" }) then
		return
	end
	local target = table.concat(args, " ")
	M.ensure_list(function(list)
		local p, err = resolve_pipeline(list, target)
		if not p then
			vim.notify("ado: " .. err, vim.log.levels.ERROR)
			return
		end
		M.show(p)
	end)
end

--- Float with pipeline details + recent runs.
function M.show(p)
	client.run({ "pipelines", "build", "list", "--definition-ids", tostring(p.id), "--top", "10" }, {
		on_success = function(builds)
			builds = builds or {}
			local lines = {}
			local build_ids = {}
			lines[#lines + 1] = "Pipeline: " .. (p.name or "?") .. "  (id: " .. tostring(p.id) .. ")"
			local folder = p.folder
			if folder and folder ~= "" and folder ~= "\\" then
				lines[#lines + 1] = "Folder:   " .. folder
			end
			if p.defaultBranch then
				lines[#lines + 1] = "Branch:   " .. tostring(p.defaultBranch)
			end
			if type(p.repository) == "table" and p.repository.name then
				lines[#lines + 1] = "Repo:     " .. p.repository.name
			end
			lines[#lines + 1] = ""
			lines[#lines + 1] = string.format("%-9s %-12s %-14s %-9s %s", "id", "number", "result", "sha", "finished")
			for _, b in ipairs(builds) do
				lines[#lines + 1] = string.format("#%-8s %-12s %-14s %-9s %s",
					tostring(b.id or "?"),
					tostring(b.buildNumber or "?"),
					tostring(b.result or b.status or "?"),
					util.truncate(tostring(b.sourceVersion or ""), 8),
					tostring(b.finishTime or "?"):gsub("T", " "):sub(1, 16))
				build_ids[#build_ids + 1] = b.id
			end
			if #builds == 0 then
				lines[#lines + 1] = "(no runs yet)"
			end
			lines[#lines + 1] = ""
			lines[#lines + 1] = "q: close · <CR>: open run in browser · C-r: run pipeline"
			local win
			local function close()
				if win and vim.api.nvim_win_is_valid(win) then
					vim.api.nvim_win_close(win, true)
				end
			end
			_, win = ui.float("Pipeline " .. tostring(p.name or ""), lines, {
				on_line = function(lnum)
					local id = build_ids[lnum]
					if id then
						vim.ui.open(M.build_url({ id = id }))
					end
				end,
				keymaps = {
					["<C-r>"] = function()
						close()
						M.run_interactive(p, nil)
					end,
				},
			})
		end,
	})
end

--- :AdoPipelineRuns [<name>]
function M.cmd_runs(args)
	if not client.ensure_context({ "project" }) then
		return
	end
	local target = args[1]

	---@param pipeline_id string|integer|nil
	local function fetch(pipeline_id)
		local az_args = { "pipelines", "build", "list", "--top", "50" }
		if pipeline_id then
			az_args[#az_args + 1] = "--definition-ids"
			az_args[#az_args + 1] = tostring(pipeline_id)
		end
		client.run(az_args, {
			on_success = function(builds)
				builds = builds or {}
				if #builds == 0 then
					vim.notify("ado: no runs found", vim.log.levels.WARN)
					return
				end
				local items = {}
				for _, b in ipairs(builds) do
					items[#items + 1] = {
						text = string.format("#%s  %s  %s/%s  %s  %s",
							tostring(b.id),
							tostring(b.buildNumber or "?"),
							tostring(b.result or "?"),
							tostring(b.status or "?"),
							util.truncate(tostring(b.sourceVersion or ""), 8),
							tostring(b.finishTime or "?"):gsub("T", " "):sub(1, 16)),
						build = b,
					}
				end
				ui.pick({
					prompt = "Pipeline runs  (CR: open in browser)",
					items = items,
					on_choice = function(item)
						vim.ui.open(M.build_url(item.build))
					end,
				})
			end,
		})
	end

	if not target then
		fetch(nil)
		return
	end
	M.ensure_list(function(list)
		local p, err = resolve_pipeline(list, target)
		if not p then
			vim.notify("ado: " .. err, vim.log.levels.ERROR)
			return
		end
		fetch(p.id)
	end)
end

--- :AdoPipelineCancel <runId>
function M.cmd_cancel(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoPipelineCancel <runId>", vim.log.levels.WARN)
		return
	end
	client.run({ "pipelines", "build", "cancel", "--id", args[1] }, {
		on_success = function()
			vim.notify("ado: cancelled build " .. args[1], vim.log.levels.INFO)
		end,
	})
end

--- :AdoPipelineOpen [<name>]
function M.cmd_open(args)
	if not client.ensure_context({ "project" }) then
		return
	end
	local target = #args > 0 and table.concat(args, " ") or nil
	if not target then
		vim.ui.open(M.project_build_url())
		return
	end
	M.ensure_list(function(list)
		local p = resolve_pipeline(list, target)
		if p then
			vim.ui.open(M.pipeline_url(p))
		else
			vim.notify("ado: pipeline not resolved; opening project builds page", vim.log.levels.WARN)
			vim.ui.open(M.project_build_url())
		end
	end)
end

----------------------------------------------------------------------------
-- :AdoPipelineAudit [<commit>]
--
-- Shows every pipeline attached to the current repo with a three-state mark
-- relative to the given commit:
--   ✓  the latest run whose source is a descendant of the commit succeeded
--   !  descendant runs exist, but the latest one did not succeed
--   ✗  no run since the commit among the scanned runs
-- Ancestry is checked with local git; when a run's source commit is not
-- available locally, that run falls back to a timestamp comparison.
----------------------------------------------------------------------------

local function iso_utc(epoch)
	return os.date("!%Y-%m-%dT%H:%M:%SZ", epoch)
end

--- Decide a pipeline's audit state from its recent builds (newest first).
---@param builds table[]
---@param sha string audited commit (full sha)
---@param commit_epoch integer|nil
---@param scan integer max runs to examine
---@return string mark, string group, string detail
local function evaluate_pipeline(builds, sha, commit_epoch, scan)
	-- sort newest first client-side (finishTime may be absent on in-progress runs)
	local sorted = {}
	for _, b in ipairs(builds or {}) do
		sorted[#sorted + 1] = b
	end
	table.sort(sorted, function(a, b)
		return tostring(a.finishTime or "") > tostring(b.finishTime or "")
	end)

	local git = require("ado.git")
	local latest_qualifying = nil
	for i, b in ipairs(sorted) do
		if i > scan then
			break
		end
		local src = b.sourceVersion
		if src and src ~= "" then
			local anc = git.is_ancestor(sha, src)
			local qualifies
			if anc == true then
				qualifies = true
			elseif anc == nil and commit_epoch then
				-- run source not available locally: timestamp heuristic
				qualifies = tostring(b.finishTime or "") >= iso_utc(commit_epoch)
			else
				qualifies = false
			end
			if qualifies then
				latest_qualifying = b
				break
			end
		end
	end

	if not latest_qualifying then
		return "✗", "AdoFail", "no run since commit"
	end

	local result = tostring(latest_qualifying.result or latest_qualifying.status or "?")
	if result:lower() == "succeeded" then
		return "✓", "AdoPass", string.format("run #%s succeeded  %s  %s",
			tostring(latest_qualifying.id),
			util.truncate(tostring(latest_qualifying.sourceVersion or ""), 8),
			tostring(latest_qualifying.finishTime or "?"):gsub("T", " "):sub(1, 16))
	end
	return "!", "AdoWarn", string.format("latest descendant run #%s %s  %s  %s",
		tostring(latest_qualifying.id),
		result,
		util.truncate(tostring(latest_qualifying.sourceVersion or ""), 8),
		tostring(latest_qualifying.finishTime or "?"):gsub("T", " "):sub(1, 16))
end

function M.cmd_audit(args)
	local git = require("ado.git")
	local root = git.root()
	if not root then
		vim.notify("ado: not inside a git repository", vim.log.levels.WARN)
		return
	end

	local commit_arg = args[1]
	local sha = git.resolve_commit(commit_arg or "HEAD", root)
	if not sha then
		vim.notify("ado: cannot resolve commit '" .. tostring(commit_arg) .. "'", vim.log.levels.WARN)
		return
	end

	local remote = git.parse_ado_remote(git.origin_url(root))
	if not remote then
		vim.notify("ado: current repository has no Azure DevOps remote — the audit needs one to find pipelines", vim.log.levels.WARN)
		return
	end
	if not client.ensure_context({ "org" }) then
		return
	end

	local commit_epoch = git.commit_time(sha, root)
	local subject = git.commit_subject(sha, root) or ""

	vim.notify(string.format("ado: auditing pipelines of %s against %s…", remote.repo, util.truncate(sha, 8)), vim.log.levels.INFO)

	client.run({ "pipelines", "list", "--repository", remote.repo }, {
		on_success = function(pipes)
			pipes = pipes or {}
			if #pipes == 0 then
				-- Defensive: if --repository wants an ID rather than a name,
				-- resolve the repo id and retry once before giving up.
				require("ado.repos").ensure_list(function(repos)
					local id
					for _, r in ipairs(repos or {}) do
						if r.name == remote.repo then
							id = r.id
							break
						end
					end
					if id and tostring(id) ~= remote.repo then
						client.run({ "pipelines", "list", "--repository", tostring(id) }, {
							on_success = function(pipes2)
								pipes2 = pipes2 or {}
								if #pipes2 > 0 then
									M.audit_run(pipes2, sha, commit_epoch, subject, remote)
								else
									vim.notify("ado: no pipelines attached to repository '" .. remote.repo .. "'", vim.log.levels.WARN)
								end
							end,
							on_error = function()
								vim.notify("ado: no pipelines attached to repository '" .. remote.repo .. "'", vim.log.levels.WARN)
							end,
						})
					else
						vim.notify("ado: no pipelines attached to repository '" .. remote.repo .. "'", vim.log.levels.WARN)
					end
				end)
				return
			end
			M.audit_run(pipes, sha, commit_epoch, subject, remote)
		end,
		on_error = function(msg)
			vim.notify(msg, vim.log.levels.ERROR)
		end,
	})
end

--- Fan out one build-list query per pipeline, then render the audit float.
function M.audit_run(pipes, sha, commit_epoch, subject, remote)
	local scan = tonumber(vim.g.ado_audit_scan) or 20
	local rows = {}
	for i, p in ipairs(pipes) do
		rows[i] = { pipeline = p, mark = "?", group = "AdoMuted", detail = "…" }
	end

	local pending = #pipes
	local function render()
		pending = pending - 1
		if pending > 0 then
			return
		end
		M.render_audit(rows, sha, commit_epoch, subject, remote)
	end

	for i, p in ipairs(pipes) do
		client.run({ "pipelines", "build", "list", "--definition-ids", tostring(p.id), "--top", tostring(scan) }, {
			on_success = function(builds)
				local mark, group, detail = evaluate_pipeline(builds or {}, sha, commit_epoch, scan)
				rows[i].mark = mark
				rows[i].group = group
				rows[i].detail = detail
				render()
			end,
			on_error = function(msg)
				rows[i].mark = "✗"
				rows[i].group = "AdoFail"
				rows[i].detail = "error: " .. util.truncate(msg, 80)
				render()
			end,
		})
	end
end

function M.render_audit(rows, sha, commit_epoch, subject, remote)
	local lines = {}
	local extmarks = {}
	local counts = { pass = 0, fail = 0, warn = 0 }

	local header = string.format("Azure Pipeline audit — %s / %s", remote.org:match("([^/]+)$") or "?", remote.project)
	lines[#lines + 1] = header
	lines[#lines + 1] = string.format("Commit: %s  %s%s",
		util.truncate(sha, 8),
		util.truncate(subject, 60),
		commit_epoch and ("  (" .. os.date("!%Y-%m-%d", commit_epoch) .. ")") or "")
	lines[#lines + 1] = ""

	for i, row in ipairs(rows) do
		if row.group == "AdoPass" then
			counts.pass = counts.pass + 1
		elseif row.group == "AdoFail" then
			counts.fail = counts.fail + 1
		elseif row.group == "AdoWarn" then
			counts.warn = counts.warn + 1
		end
		local name = row.pipeline.name or "?"
		lines[#lines + 1] = string.format("  %s %-40s %s", row.mark, util.truncate(name, 40), row.detail)
		extmarks[#extmarks + 1] = { row = #lines, col = 2, len = #row.mark, group = row.group }
	end

	lines[#lines + 1] = ""
	lines[#lines + 1] = string.format("✓ %d   ✗ %d   ! %d", counts.pass, counts.fail, counts.warn)
	lines[#lines + 1] = "q: close · <CR>: open pipeline in browser"

	ui.float("AdoPipelineAudit", lines, {
		extmarks = extmarks,
		on_line = function(lnum)
			local row = rows[lnum - 3] -- skip header (3 lines)
			if row and row.pipeline then
				vim.ui.open(M.pipeline_url(row.pipeline))
			end
		end,
	})
end

-- Exposed for testing.
M._parse_yaml_parameters = parse_yaml_parameters

return M