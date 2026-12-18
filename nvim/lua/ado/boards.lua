-- Azure Boards commands.
local cache = require("ado.cache")
local client = require("ado.client")
local ui = require("ado.ui")
local util = require("ado.util")

local M = {}

local function project_key()
	local ctx = client.context()
	return ctx.project or "*"
end

--- Default query for :AdoWorkItemList: items assigned to the signed-in user
--- (the @me macro resolves server-side), excluding closed/removed items.
--- Override with vim.g.ado_default_wiql.
local function default_wiql()
	if type(vim.g.ado_default_wiql) == "string" and vim.g.ado_default_wiql ~= "" then
		return vim.g.ado_default_wiql
	end
	return "SELECT [System.Id], [System.Title], [System.State], [System.WorkItemType], [System.AssignedTo] "
		.. "FROM workitems "
		.. "WHERE [System.AssignedTo] = @me "
		.. "AND [System.State] <> 'Closed' AND [System.State] <> 'Removed' "
		.. "ORDER BY [System.ChangedDate] DESC"
end

function M.workitem_url(id)
	local ctx = client.context()
	return string.format("https://dev.azure.com/%s/%s/_workitems/edit/%s",
		util.org_name(ctx.org) or "", util.urlencode(ctx.project or ""), tostring(id))
end

--- :AdoWorkItemList [wiql]
function M.cmd_list(args)
	if not client.ensure_context({ "project" }) then
		return
	end
	local wiql = #args > 0 and table.concat(args, " ") or default_wiql()
	client.run({ "boards", "query", "--wiql", wiql }, {
		on_success = function(items)
			items = items or {}
			local ids = {}
			local list_items = {}
			for _, it in ipairs(items) do
				ids[#ids + 1] = tostring(it.id)
				local fields = it.fields or {}
				local assigned = util.field_text(fields["System.AssignedTo"])
				list_items[#list_items + 1] = {
					text = string.format("#%-7s [%s] %s — %s%s",
						tostring(it.id),
						tostring(fields["System.WorkItemType"] or "?"),
						tostring(fields["System.State"] or "?"),
						util.truncate(util.field_text(fields["System.Title"]), 80),
						(assigned ~= "") and ("  (" .. assigned .. ")") or ""),
					id = tostring(it.id),
				}
			end
			cache.set("wi", project_key(), ids)
			if #list_items == 0 then
				vim.notify("ado: no work items match the query", vim.log.levels.WARN)
				return
			end
			ui.pick({
				prompt = "Work items  (CR: details · C-o: open in browser)",
				items = list_items,
				on_choice = function(item)
					M.cmd_show({ item.id })
				end,
				actions = {
					["<C-o>"] = function(item)
						vim.ui.open(M.workitem_url(item.id))
					end,
				},
			})
		end,
	})
end

--- Cached work item IDs from the default query; fetches when stale.
--- Used to warm completion for :AdoWorkItemShow & friends on a cache miss.
---@param cb fun(ids: string[]|nil)
function M.ensure_wiids(cb)
	local data = cache.get("wi", project_key())
	if data then
		cb(data)
		return
	end
	if not client.context().project then
		cb(nil)
		return
	end
	client.run({ "boards", "query", "--wiql", default_wiql() }, {
		on_success = function(items)
			local ids = {}
			for _, it in ipairs(items or {}) do
				ids[#ids + 1] = tostring(it.id)
			end
			cache.set("wi", project_key(), ids)
			cb(ids)
		end,
		on_error = function()
			cb(nil)
		end,
	})
end

--- Work item discussion comments (best effort). The azure-devops extension
--- exposes the wit "comments" resource; it needs an explicit preview api-version.
---@param id string|integer work item id
---@param cb fun(comments: table[]|nil, err: string|nil)
function M.ensure_discussions(id, cb)
	local ctx = client.context()
	if not ctx.project then
		cb(nil, "no project context")
		return
	end
	client.run({
		"devops", "invoke", "--area", "wit", "--resource", "comments",
		"--route-parameters", "project=" .. ctx.project, "workItemId=" .. tostring(id),
		"--api-version", "7.1-preview",
	}, {
		no_project = true, -- invoke takes --org but not --project
		on_success = function(data)
			local comments = type(data) == "table" and data.comments or {}
			cb(comments)
		end,
		on_error = function(msg)
			cb(nil, msg)
		end,
	})
end

--- :AdoWorkItemShow <id>
function M.cmd_show(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoWorkItemShow <id>", vim.log.levels.WARN)
		return
	end
	local id = args[1]
	-- Fetch the work item and its discussion in parallel; render once both land.
	local wi, comments, comments_err
	local got_wi, got_disc, failed = false, false, false
	local function maybe_render()
		if failed then
			return
		end
		if got_wi and got_disc then
			M.render_show(id, wi, comments, comments_err)
		end
	end
	client.run({ "boards", "work-item", "show", "--id", id }, {
		no_project = true, -- work-item commands take --org but not --project
		on_success = function(w)
			if type(w) ~= "table" then
				vim.notify("ado: unexpected work item payload", vim.log.levels.ERROR)
				failed = true
				return
			end
			wi = w
			got_wi = true
			maybe_render()
		end,
		on_error = function(msg)
			vim.notify(msg, vim.log.levels.ERROR)
			failed = true
		end,
	})
	M.ensure_discussions(id, function(c, err)
		comments, comments_err = c, err
		got_disc = true
		maybe_render()
	end)
end

--- Render the work item float, including the discussion section.
function M.render_show(id, wi, comments, comments_err)
	local fields = wi.fields or {}
	local lines = {}
	lines[#lines + 1] = string.format("Work item #%s  [%s]  %s",
		tostring(wi.id or id),
		tostring(fields["System.WorkItemType"] or "?"),
		tostring(fields["System.Title"] or ""))
	lines[#lines + 1] = string.rep("─", math.min(72, vim.o.columns - 4))

	local seen = {}
	local order = {
		"System.State",
		"System.Reason",
		"System.AssignedTo",
		"System.AreaPath",
		"System.IterationPath",
		"System.Tags",
		"System.ChangedDate",
	}
	local function add_field(key)
		local value = fields[key]
		if value == nil then
			return
		end
		seen[key] = true
		local s = util.field_text(value):gsub("%s+", " ")
		if s == "" then
			return
		end
		lines[#lines + 1] = string.format("%-14s %s", key:gsub("^System%.", "") .. ":", util.truncate(s, 110))
	end
	for _, key in ipairs(order) do
		add_field(key)
	end
	local keys = {}
	for k in pairs(fields) do
		keys[#keys + 1] = k
	end
	table.sort(keys)
	for _, k in ipairs(keys) do
		if not seen[k] and not k:match("History") then
			add_field(k)
		end
	end

	-- Discussion
	lines[#lines + 1] = ""
	if comments_err then
		lines[#lines + 1] = "Discussion: unavailable (" .. util.truncate(comments_err, 80) .. ")"
	elseif not comments or #comments == 0 then
		lines[#lines + 1] = "Discussion: (none)"
	else
		table.sort(comments, function(a, b)
			return tostring(a.createdDate or "") < tostring(b.createdDate or "")
		end)
		lines[#lines + 1] = string.format("Discussion (%d):", #comments)
		for _, c in ipairs(comments) do
			local author = c.createdBy or {}
			local who = author.displayName or author.uniqueName or "?"
			local when = tostring(c.createdDate or ""):gsub("T", " "):sub(1, 16)
			local text = util.strip_html(c.text):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
			lines[#lines + 1] = string.format("  %s · %s: %s", who, when, text)
		end
	end

	lines[#lines + 1] = ""
	lines[#lines + 1] = "q: close · o/<CR>: open in browser"
	local url = M.workitem_url(wi.id or id)
	ui.float("Work item #" .. tostring(wi.id or id), lines, {
		keymaps = {
			o = function()
				vim.ui.open(url)
			end,
			["<CR>"] = function()
				vim.ui.open(url)
			end,
		},
	})
end

--- Work item types for the current project, via REST passthrough. Falls back
--- to nil (free-text prompt) when unavailable.
function M.ensure_types(cb)
	local data = cache.get("types", project_key())
	if data then
		cb(data)
		return
	end
	client.run({ "devops", "invoke", "--area", "wit", "--resource", "workitemtypes", "--http-method", "GET" }, {
		no_project = true, -- invoke takes --org but not --project
		on_success = function(data)
			local names = {}
			local values = type(data) == "table" and data.value or nil
			if type(values) == "table" then
				for _, t in ipairs(values) do
					if type(t) == "table" and t.name then
						names[#names + 1] = t.name
					end
				end
			end
			if #names > 0 then
				cache.set("types", project_key(), names)
			end
			cb(#names > 0 and names or nil)
		end,
		on_error = function()
			cb(nil)
		end,
	})
end

--- :AdoWorkItemCreate
function M.cmd_create()
	if not client.ensure_context({ "project" }) then
		return
	end
	M.ensure_types(function(types)
		local function after_type(wtype)
			if wtype == nil or wtype == "" then
				return
			end
			vim.ui.input({ prompt = "Title: " }, function(title)
				if title == nil or title == "" then
					return
				end
				vim.ui.input({ prompt = "Description (empty to skip): " }, function(desc)
					local az_args = { "boards", "work-item", "create", "--type", wtype, "--title", title }
					if desc and desc ~= "" then
						az_args[#az_args + 1] = "--description"
						az_args[#az_args + 1] = desc
					end
					client.run(az_args, {
						on_success = function(data)
							local id = type(data) == "table" and data.id or nil
							vim.notify("ado: created work item" .. (id and (" #" .. id) or ""), vim.log.levels.INFO)
							cache.invalidate("wi")
						end,
					})
				end)
			end)
		end
		if types and #types > 0 then
			vim.ui.select(types, { prompt = "Work item type:" }, function(choice)
				after_type(choice)
			end)
		else
			vim.ui.input({ prompt = "Work item type: ", default = "Task" }, after_type)
		end
	end)
end

local UPDATE_FIELDS = {
	{ label = "state", flag = "--state", prompt = "New state: ", needs_reason = true },
	{ label = "assigned-to", flag = "--assigned-to", prompt = "Assign to: " },
	{ label = "title", flag = "--title", prompt = "New title: " },
}

--- :AdoWorkItemUpdate <id>
function M.cmd_update(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoWorkItemUpdate <id>", vim.log.levels.WARN)
		return
	end
	local id = args[1]
	local labels = {}
	for _, f in ipairs(UPDATE_FIELDS) do
		labels[#labels + 1] = f.label
	end
	vim.ui.select(labels, { prompt = "Update which field?" }, function(choice_label)
		if choice_label == nil then
			return
		end
		local field
		for _, f in ipairs(UPDATE_FIELDS) do
			if f.label == choice_label then
				field = f
			end
		end
		if not field then
			return
		end
		vim.ui.input({ prompt = field.prompt }, function(value)
			if value == nil or value == "" then
				return
			end
			local az_args = { "boards", "work-item", "update", "--id", id, field.flag, value }
			if field.needs_reason then
				vim.ui.input({ prompt = "Reason (empty to skip): ", default = value }, function(reason)
					if reason and reason ~= "" then
						az_args[#az_args + 1] = "--reason"
						az_args[#az_args + 1] = reason
					end
					M.run_update(az_args, id)
				end)
			else
				M.run_update(az_args, id)
			end
		end)
	end)
end

function M.run_update(az_args, id)
	client.run(az_args, {
		no_project = true, -- work-item commands take --org but not --project
		on_success = function()
			vim.notify("ado: updated work item #" .. id, vim.log.levels.INFO)
			cache.invalidate("wi")
		end,
	})
end

--- :AdoWorkItemComment <id> [text]
function M.cmd_comment(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoWorkItemComment <id> [text]", vim.log.levels.WARN)
		return
	end
	local id = args[1]
	local default = #args > 1 and table.concat(vim.list_slice(args, 2), " ") or ""
	vim.ui.input({ prompt = "Comment: ", default = default }, function(text)
		if text == nil or text == "" then
			return
		end
		client.run({ "boards", "work-item", "update", "--id", id, "--discussion", text }, {
			no_project = true, -- work-item commands take --org but not --project
			on_success = function()
				vim.notify("ado: comment added to #" .. id, vim.log.levels.INFO)
			end,
		})
	end)
end

--- :AdoWorkItemOpen <id>
function M.cmd_open(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoWorkItemOpen <id>", vim.log.levels.WARN)
		return
	end
	if not client.ensure_context({ "project" }) then
		return
	end
	vim.ui.open(M.workitem_url(args[1]))
end

return M
