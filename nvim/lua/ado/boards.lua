-- Azure Boards commands.
local cache = require("ado.cache")
local client = require("ado.client")
local form = require("ado.form")
local ui = require("ado.ui")
local util = require("ado.util")

local M = {}

-- Heuristic grouping for the middle column of the web-style work item view:
-- map the tail of a field reference name to a section heading (the web form's
-- Planning/Classification/… groups come from the process layout, which is not
-- part of the work item payload). Unmapped fields land in "Other". Tunable.
local FIELD_SECTIONS = {
	{ "Planning", { "StoryPoints", "StoryEstimate", "Priority", "Risk", "CDSRequestDate", "TestedBy", "OriginalEstimate", "Effort", "BusinessValue", "Value" } },
	{ "Classification", { "Initiative", "Capability", "Feature", "Epic" } },
	{ "Board", { "Board", "BoardColumn" } },
}
local SECTION_ORDER = { "Planning", "Classification", "Board", "Other" }
local SECTION_OF = {}
for _, entry in ipairs(FIELD_SECTIONS) do
	for _, tail in ipairs(entry[2]) do
		SECTION_OF[tail:lower():gsub("%s+", "")] = entry[1]
	end
end

-- Fields rendered in the header/grid or the left column, not the middle one.
local HEADER_FIELDS = {
	["System.Id"] = true,
	["System.Title"] = true,
	["System.WorkItemType"] = true,
	["System.State"] = true,
	["System.Reason"] = true,
	["System.AssignedTo"] = true,
	["System.AreaPath"] = true,
	["System.IterationPath"] = true,
	["System.Tags"] = true,
	["System.ChangedDate"] = true,
	["System.ChangedBy"] = true,
	["System.Description"] = true,
	["System.History"] = true,
}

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

--- Resolve identity GUIDs to display names via `az devops user show`, in
--- parallel. Callbacks once all lookups land.
---@param guids string[] lowercased GUIDs
---@param cb fun(map: table<string, string>)
local function resolve_identities(guids, cb)
	local map = {}
	local pending = #guids
	if pending == 0 then
		cb(map)
		return
	end
	local function done()
		pending = pending - 1
		if pending == 0 then
			cb(map)
		end
	end
	for _, guid in ipairs(guids) do
		client.run({ "devops", "user", "show", "--user", guid }, {
			no_project = true, -- user show takes --org but not --project
			on_success = function(u)
				local user = type(u) == "table" and (u.user or u) or {}
				local name = user.displayName or user.mailAddress or user.principalName
				if name and name ~= "" then
					map[guid] = name
				end
				done()
			end,
			on_error = function()
				done()
			end,
		})
	end
end

--- Work item discussion comments (best effort). The azure-devops extension
--- exposes the wit "comments" resource; it needs an explicit preview api-version.
--- Also resolves text-format "@<guid>" mention markers that have no display
--- name in the item's HTML anchors, via `az devops user show`.
---@param id string|integer work item id
---@param cb fun(comments: table[]|nil, err: string|nil, mentions: table<string, string>|nil)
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
			local map = {}
			for _, c in ipairs(comments) do
				util.collect_mentions(c.text, map)
			end
			local unresolved, seen = {}, {}
			for _, c in ipairs(comments) do
				for guid in tostring(c.text or ""):gmatch("@<([0-9a-fA-F-]+)>") do
					local l = guid:lower()
					if not map[l] and not seen[l] then
						seen[l] = true
						unresolved[#unresolved + 1] = l
					end
				end
			end
			if #unresolved == 0 then
				cb(comments, nil, map)
				return
			end
			resolve_identities(unresolved, function(resolved)
				for k, v in pairs(resolved) do
					map[k] = v
				end
				cb(comments, nil, map)
			end)
		end,
		on_error = function(msg)
			cb(nil, msg)
		end,
	})
end

--- Work item relations (Parent/Child/PR links), best effort. Powers the
--- "Related Work" / "Pull Request" sections of the web-style view.
---@param id string|integer work item id
---@param cb fun(relations: table[])
function M.ensure_relations(id, cb)
	local ctx = client.context()
	if not ctx.project then
		cb({})
		return
	end
	client.run({
		"devops", "invoke", "--area", "wit", "--resource", "workItemsRelations",
		"--route-parameters", "project=" .. ctx.project, "id=" .. tostring(id),
		"--api-version", "7.1-preview",
	}, {
		no_project = true, -- invoke takes --org but not --project
		on_success = function(data)
			local relations = type(data) == "table" and data.value or {}
			cb(relations)
		end,
		on_error = function()
			cb({})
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
	-- Fetch the work item, discussion and relations in parallel; render once
	-- all three land (relations failures degrade silently).
	local wi, comments, comments_err, relations, mention_map
	local got_wi, got_disc, got_rel, failed = false, false, false, false
	local function maybe_render()
		if failed then
			return
		end
		if got_wi and got_disc and got_rel then
			M.render_show(id, wi, comments, comments_err, relations, mention_map)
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
	M.ensure_discussions(id, function(c, err, map)
		comments, comments_err, mention_map = c, err, map
		got_disc = true
		maybe_render()
	end)
	M.ensure_relations(id, function(r)
		relations = r
		got_rel = true
		maybe_render()
	end)
end

--- Render the work item float, styled after the Azure DevOps web form:
--- full-width header (breadcrumb, title, assignee/tags, state grid) and a
--- responsive 3→2→1 column body with underlined section headings.
function M.render_show(id, wi, comments, comments_err, relations, mention_map)
	local fields = wi.fields or {}
	local W = math.max(40, vim.o.columns - 6)
	local frac = form.profile()
	-- 1-space gutter between columns when the profile has more than one
	local gutter = #frac >= 2 and 1 or 0
	local widths = form.widths(frac, W - gutter * math.max(0, #frac - 1))
	local starts, acc = {}, 0
	for i = 1, #frac do
		starts[i] = acc
		acc = acc + widths[i] + gutter
	end
	-- column widths that stay valid when the profile has fewer columns
	local w1 = widths[1]
	local w2 = widths[2] or widths[1]
	local w3 = widths[3] or widths[2] or widths[1]

	local lines = {}
	local hls = {}
	local function add(text)
		lines[#lines + 1] = text
		return #lines
	end
	local function mark(row, col, len, group)
		if len > 0 and group then
			hls[#hls + 1] = { row = row, col = col, len = len, group = group }
		end
	end

	-- ---------------- header ----------------
	local wtype = tostring(fields["System.WorkItemType"] or "?")
	local wid = tostring(wi.id or id)
	local title = util.field_text(fields["System.Title"])
	local assigned = util.field_text(fields["System.AssignedTo"])
	local state = tostring(fields["System.State"] or "")

	-- breadcrumb: "USER STORY 138436"
	local row = add(string.format("%s %s", wtype:upper(), wid))
	mark(row, 0, #wtype, "AdoLink")

	-- title
	row = add(wid .. "  " .. title)
	mark(row, 0, #wid, "AdoSection")

	-- assignee · comments · tag chips
	local tag_list = {}
	for t in tostring(fields["System.Tags"] or ""):gmatch("([^;]+)") do
		t = t:gsub("^%s+", ""):gsub("%s+$", "")
		if t ~= "" then
			tag_list[#tag_list + 1] = t
		end
	end
	local meta_parts = {
		{ "[" .. util.initials(assigned) .. "]", "AdoChip" },
		{ " " .. assigned .. "  ·  " },
		{
			(#(comments or {}) == 1) and "1 Comment" or (#(comments or {}) .. " Comments"),
			(#(comments or {})) > 0 and "AdoLink" or nil,
		},
	}
	for _, t in ipairs(tag_list) do
		meta_parts[#meta_parts + 1] = { "  [" .. t .. "]", "AdoChip" }
	end
	local meta, meta_hls = form.join_segments(meta_parts)
	row = add(meta)
	for _, m in ipairs(meta_hls) do
		mark(row, m.col, m.len, m.group)
	end

	-- state/area and reason/iteration grid, "Updated by …" right-aligned
	local half = math.floor(W / 2)
	local updated_by = util.field_text(fields["System.ChangedBy"])
	if updated_by == "" then
		updated_by = assigned
	end
	local updated = ""
	if updated_by ~= "" or fields["System.ChangedDate"] ~= nil then
		updated = "Updated by " .. updated_by .. ": " .. util.rel_time(fields["System.ChangedDate"])
	end
	local area = util.field_text(fields["System.AreaPath"])
	local reason = util.field_text(fields["System.Reason"])
	local iteration = util.field_text(fields["System.IterationPath"])

	local function cell(label, value, width)
		local s = label .. string.rep(" ", math.max(1, 8 - #label))
		value = value or ""
		if width and #value > width - 8 then
			value = util.truncate(value, math.max(0, width - 8))
		end
		s = s .. value
		if width and #s < width then
			s = s .. string.rep(" ", width - #s)
		end
		return s
	end

	local row_a = cell("State", "● " .. state, half)
	if #updated + 2 <= W - half then
		row_a = row_a .. cell("Area", area, W - #row_a - #updated - 4)
		row_a = row_a .. string.rep(" ", math.max(0, W - #row_a - #updated)) .. updated
	end
	row = add(row_a)
	mark(row, 0, #"State", "AdoMuted")
	mark(row, 8, #"● ", util.state_hl(state))
	if #row_a > half then
		mark(row, half, #"Area", "AdoMuted")
	end

	local row_b = cell("Reason", reason, half) .. cell("Iteration", iteration, W - half)
	row = add(row_b)
	mark(row, 0, #"Reason", "AdoMuted")
	mark(row, half, #"Iteration", "AdoMuted")

	add("")
	local header_rows = #lines

	-- ---------------- columns ----------------
	local left, middle, right = {}, {}, {}
	local left_hls, middle_hls, right_hls = {}, {}, {}
	local function chls(tbl, r, col, len, group)
		if len > 0 and group then
			tbl[#tbl + 1] = { row = r, col = col, len = len, group = group }
		end
	end
	local function section(lines_t, hls_t, title, width)
		local r = #lines_t + 1
		lines_t[r] = title
		lines_t[r + 1] = form.rule(width)
		chls(hls_t, r, 0, #title, "AdoSection")
		chls(hls_t, r + 1, 0, width, "AdoRule")
	end

	-- left column: description, acceptance criteria, discussion
	-- mentions arrive as HTML anchors in some comments and as raw "@<guid>"
	-- markers in text-format ones; harvest the GUID→name map from the anchors
	-- so the raw markers can be resolved too
	mention_map = mention_map or {}
	for _, c in ipairs(comments or {}) do
		util.collect_mentions(c.text, mention_map)
	end
	util.collect_mentions(fields["System.Description"], mention_map)

	section(left, left_hls, "Description", w1)
	for _, ln in ipairs(form.hwrap(util.strip_html(util.expand_mentions(fields["System.Description"], mention_map), { bold = true }), w1 - 1)) do
		left[#left + 1] = ln
	end

	section(left, left_hls, "Acceptance Criteria", w1)
	local ac_key
	for k in pairs(fields) do
		if k:match("Acceptance") then
			ac_key = k
			break
		end
	end
	local ac = ac_key and util.strip_html(fields[ac_key], { bold = true }) or nil
	if ac == nil or ac:gsub("%s+", "") == "" then
		local r = #left + 1
		left[r] = "Click to add Acceptance Criteria."
		chls(left_hls, r, 0, #left[r], "AdoMuted")
	else
		for _, ln in ipairs(form.hwrap(ac, w1 - 1)) do
			left[#left + 1] = ln
		end
	end

	section(left, left_hls, "Discussion", w1)
	if comments_err then
		local r = #left + 1
		left[r] = "unavailable (" .. util.truncate(tostring(comments_err), w1 - 14) .. ")"
		chls(left_hls, r, 0, #left[r], "AdoMuted")
	elseif not comments or #comments == 0 then
		local r = #left + 1
		left[r] = "(none)"
		chls(left_hls, r, 0, #left[r], "AdoMuted")
	else
		local sorted = {}
		for i, c in ipairs(comments) do
			sorted[i] = c
		end
		table.sort(sorted, function(a, b)
			return tostring(a.createdDate or "") < tostring(b.createdDate or "")
		end)
		for _, c in ipairs(sorted) do
			local author = c.createdBy or {}
			local who = author.displayName or author.uniqueName or "?"
			local init = util.initials(who)
			local r = #left + 1
			left[r] = string.format("[%s] %s  ·  %s", init, who, util.rel_time(c.createdDate))
			chls(left_hls, r, 0, #(init) + 2, "AdoChip")
			chls(left_hls, r, #(init) + 3, #who, "AdoMuted")
			for _, ln in ipairs(form.hwrap(util.strip_html(util.expand_mentions(c.text, mention_map), { bold = true }), w1 - 1)) do
				left[#left + 1] = ln
			end
			left[#left + 1] = ""
		end
	end
	for _, m in ipairs(form.unbold(left, "AdoBold")) do
		left_hls[#left_hls + 1] = m
	end

	-- middle column: heuristic field grouping
	local groups = {}
	local keys = {}
	for k in pairs(fields) do
		keys[#keys + 1] = k
	end
	table.sort(keys)
	for _, k in ipairs(keys) do
		if not HEADER_FIELDS[k] and not k:match("History") and not k:match("Acceptance") then
			local tail = k:match("%.([^%.]+)$") or k
			local sec = SECTION_OF[tail:lower():gsub("%s+", "")] or "Other"
			groups[sec] = groups[sec] or {}
			groups[sec][#groups[sec] + 1] = {
				label = (tail:gsub("%u", function(c) return " " .. c end)):gsub("^%s+", ""),
				value = util.field_text(fields[k]),
			}
		end
	end
	for _, sec in ipairs(SECTION_ORDER) do
		local items = groups[sec]
		if items then
			section(middle, middle_hls, sec, w2)
			for _, f in ipairs(items) do
				local r = #middle + 1
				middle[r] = f.label
				chls(middle_hls, r, 0, #f.label, "AdoMuted")
				for _, ln in ipairs(form.hwrap(f.value, w2 - 1)) do
					middle[#middle + 1] = ln
				end
			end
		end
	end

	-- right column: pull requests + related work from relations
	if relations and #relations > 0 then
		local prs, rels = {}, {}
		for _, rel in ipairs(relations) do
			local url = tostring(rel.url or "")
			local target = url:match("edit/(%d+)") or url:match("pullrequest/(%d+)") or url:match("/(%d+)$")
			if url:match("pullrequest") then
				prs[#prs + 1] = target
			else
				rels[#rels + 1] = { rel = tostring(rel.rel or "Related"), id = target }
			end
		end
		if #prs > 0 then
			section(right, right_hls, "Pull Request", w3)
			for _, pid in ipairs(prs) do
				local r = #right + 1
				right[r] = "#?" .. tostring(pid)
				chls(right_hls, r, 0, #tostring(pid) + 1, "AdoLink")
			end
		end
		if #rels > 0 then
			section(right, right_hls, "Related Work", w3)
			for _, rel in ipairs(rels) do
				local r = #right + 1
				right[r] = string.format("%-8s #%s", rel.rel, tostring(rel.id))
				chls(right_hls, r, 8, #tostring(rel.id) + 1, "AdoLink")
			end
		end
	end

	-- 2-column mode: the right column folds under the middle one
	if #frac < 3 and #right > 0 then
		local off = #middle
		for _, ln in ipairs(right) do
			middle[#middle + 1] = ln
		end
		for _, m in ipairs(right_hls) do
			middle_hls[#middle_hls + 1] = { row = m.row + off, col = m.col, len = m.len, group = m.group }
		end
		right, right_hls = {}, {}
	end

	-- ---------------- compose columns ----------------
	local cols = { left, middle, right }
	local composed, base_off = {}, {}
	if #frac == 1 then
		local off = 0
		for i, col in ipairs(cols) do
			base_off[i] = off
			off = off + #col + 1
			if i > 1 then
				composed[#composed + 1] = ""
			end
			for _, ln in ipairs(col) do
				composed[#composed + 1] = ln
			end
		end
	else
		composed = form.compose(cols, widths, gutter == 1 and " " or nil)
		for i = 1, 3 do
			base_off[i] = 0
		end
	end
	for _, ln in ipairs(composed) do
		lines[#lines + 1] = ln
	end

	-- shift column-local highlight rows onto the composed buffer
	for i, tbl in ipairs({ left_hls, middle_hls, right_hls }) do
		for _, m in ipairs(tbl) do
			mark(header_rows + base_off[i] + m.row, m.col + (#frac == 1 and 0 or starts[i]), m.len, m.group)
		end
	end

	lines[#lines + 1] = ""
	local hint = "q: close · o/<CR>: open in browser"
	local hint_row = add(hint)
	mark(hint_row, 0, #hint, "AdoMuted")

	-- alignment never depends on line length, and trailing padding would be
	-- drawn as trail whitespace by users with :set list — strip it
	for i, ln in ipairs(lines) do
		lines[i] = ln:gsub("%s+$", "")
	end

	local url = M.workitem_url(wi.id or id)
	ui.float("Work item #" .. wid, lines, {
		wrap = false,
		width = W + 2,
		extmarks = hls,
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
