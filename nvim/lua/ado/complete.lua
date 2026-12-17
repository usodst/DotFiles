-- Command-line completion sources (customlist functions). Each source serves
-- cached data and warms the cache on a miss, so completion never blocks:
-- candidates appear as the user keeps typing.
local cache = require("ado.cache")
local client = require("ado.client")
local git = require("ado.git")
local util = require("ado.util")

local M = {}

local last_warm = {} ---@type table<string, integer>

--- Throttle cache-warming triggers (a miss can otherwise fire per keystroke).
local function warm_once(source, fn)
	local now = os.time()
	if last_warm[source] and now - last_warm[source] < 5 then
		return
	end
	last_warm[source] = now
	fn()
end

local function project_key()
	local ctx = client.context()
	return ctx.project or "*"
end

--- Cached list of objects exposing `.name`; triggers an async warm on miss.
local function cached_names(source, key, warm)
	local data = cache.get(source, key)
	if not data then
		warm_once(source, warm)
		return {}
	end
	local words = {}
	for _, item in ipairs(data) do
		if type(item) == "table" and item.name then
			words[#words + 1] = item.name
		end
	end
	return words
end

local function quoted(words)
	local out = {}
	for i, w in ipairs(words) do
		out[i] = util.completion_word(w)
	end
	return out
end

--- Pipeline names for the current project.
function M.pipelines(lead)
	return quoted(util.filter_words(cached_names("pipelines", project_key(), function()
		require("ado.pipelines").ensure_list(function() end)
	end), lead))
end

--- Repository names for the current project.
function M.repos(lead)
	return quoted(util.filter_words(cached_names("repos", project_key(), function()
		require("ado.repos").ensure_list(function() end)
	end), lead))
end

--- Recent commits of the current repo, as "short-sha" words with the subject
--- in the menu column. git log is local and fast, so this fetches synchronously
--- on a cache miss.
function M.commits(lead)
	local root = git.root()
	if not root then
		return {}
	end
	local data = cache.get("commits", root)
	if not data then
		data = git.log(200)
		cache.set("commits", root, data)
	end
	lead = lead or ""
	local lower = lead:lower()
	local out = {}
	for _, e in ipairs(data) do
		if lower == "" or e.sha:lower():find(lower, 1, true) or e.subject:lower():find(lower, 1, true) then
			out[#out + 1] = {
				word = e.sha,
				abbr = e.sha,
				menu = util.truncate(e.subject, 60) .. "  (" .. e.reldate .. ")",
			}
			if #out >= 200 then
				break
			end
		end
	end
	return out
end

--- Work item IDs from the default work-item query (warms the cache on miss).
function M.wiids(lead)
	local data = cache.get("wi", project_key())
	if not data then
		warm_once("wi", function()
			require("ado.boards").ensure_wiids(function() end)
		end)
		data = {}
	end
	return util.filter_words(data, lead)
end

--- Pull request IDs of active PRs (warms the cache on miss).
function M.prids(lead)
	local data = cache.get("prs", project_key())
	if not data then
		warm_once("prs", function()
			require("ado.repos").ensure_pr_list(function() end)
		end)
		data = {}
	end
	return util.filter_words(data, lead)
end

return M