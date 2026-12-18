-- Azure Repos commands: repositories, pull requests, branches.
local cache = require("ado.cache")
local client = require("ado.client")
local ui = require("ado.ui")
local util = require("ado.util")

local M = {}

local function project_key()
	local ctx = client.context()
	return ctx.project or "*"
end

--- Cached repository list for the current project; fetches when stale.
---@param cb fun(list: table[])
function M.ensure_list(cb)
	local data = cache.get("repos", project_key())
	if data then
		cb(data)
		return
	end
	client.run({ "repos", "list" }, {
		on_success = function(list)
			list = list or {}
			cache.set("repos", project_key(), list)
			cb(list)
		end,
	})
end

--- Cached active pull request IDs for the current project; fetches when stale.
--- Used to warm completion for :AdoPullRequestShow & friends on a cache miss.
---@param cb fun(ids: string[]|nil)
function M.ensure_pr_list(cb)
	local data = cache.get("prs", project_key())
	if data then
		cb(data)
		return
	end
	if not client.context().project then
		cb(nil)
		return
	end
	client.run({ "repos", "pr", "list", "--status", "active", "--top", "100" }, {
		on_success = function(prs)
			local ids = vim.tbl_map(function(pr)
				return tostring(pr.pullRequestId)
			end, prs or {})
			cache.set("prs", project_key(), ids)
			cb(ids)
		end,
		on_error = function()
			cb(nil)
		end,
	})
end

--- The signed-in user's email/UPN (for --mine style filtering).
function M.my_email(cb)
	local data = cache.get("me", "*")
	if data then
		cb(data)
		return
	end
	client.run({ "account", "show", "--query", "user.name" }, {
		no_context = true,
		on_success = function(data)
			local email = type(data) == "string" and data or nil
			if email then
				cache.set("me", "*", email)
			end
			cb(email)
		end,
		on_error = function()
			cb(nil)
		end,
	})
end

function M.repo_url(repo)
	local ctx = client.context()
	return string.format("https://dev.azure.com/%s/%s/_git/%s",
		util.org_name(ctx.org) or "", util.urlencode(ctx.project or ""), util.urlencode(repo or ""))
end

function M.pr_url(pr)
	local ctx = client.context()
	local repo = type(pr.repository) == "table" and pr.repository.name or ""
	if repo ~= "" then
		return string.format("https://dev.azure.com/%s/%s/_git/%s?_a=pullrequest&id=%s",
			util.org_name(ctx.org) or "", util.urlencode(ctx.project or ""), util.urlencode(repo), tostring(pr.pullRequestId))
	end
	-- no repo context: fall back to the project home page
	return string.format("https://dev.azure.com/%s/%s",
		util.org_name(ctx.org) or "", util.urlencode(ctx.project or ""))
end

local function repo_line(r)
	local parts = { r.name or "?" }
	if r.defaultBranch then
		parts[#parts + 1] = "(branch: " .. tostring(r.defaultBranch) .. ")"
	end
	return table.concat(parts, "  ")
end

local function pr_line(pr)
	local creator = pr.createdBy or {}
	return string.format("#%s  [%s]  %s  (%s → %s)  @%s",
		tostring(pr.pullRequestId),
		tostring(pr.status or "?"),
		util.truncate(tostring(pr.title or ""), 60),
		tostring(pr.sourceRefName or "?"):gsub("^refs/heads/", ""),
		tostring(pr.targetRefName or "?"):gsub("^refs/heads/", ""),
		tostring(creator.displayName or creator.uniqueName or "?"))
end

--- :AdoRepos
function M.cmd_repos()
	if not client.ensure_context({ "project" }) then
		return
	end
	M.ensure_list(function(list)
		if #list == 0 then
			vim.notify("ado: no repositories in this project", vim.log.levels.WARN)
			return
		end
		local items = {}
		for _, r in ipairs(list) do
			items[#items + 1] = { text = repo_line(r), repo = r }
		end
		ui.pick({
			prompt = "Repositories  (CR: pull requests · C-o: open in browser)",
			items = items,
			on_choice = function(item)
				M.cmd_pr_list({ "--repo", item.repo.name })
			end,
			actions = {
				["<C-o>"] = function(item)
					vim.ui.open(M.repo_url(item.repo.name))
				end,
			},
		})
	end)
end

--- :AdoPullRequestList [--mine] [--repo <name>] [--status <status>] [--top <n>]
function M.cmd_pr_list(args)
	if not client.ensure_context({ "project" }) then
		return
	end
	local opts = { mine = false, repo = nil, status = "active", top = "100" }
	local i = 1
	while i <= #args do
		local a = args[i]
		if a == "--mine" then
			opts.mine = true
		elseif a == "--repo" then
			i = i + 1
			opts.repo = args[i]
		elseif a:match("^%-%-repo=") then
			opts.repo = a:match("^%-%-repo=(.*)$")
		elseif a == "--status" then
			i = i + 1
			opts.status = args[i]
		elseif a == "--top" then
			i = i + 1
			opts.top = args[i]
		end
		i = i + 1
	end

	local az_args = { "repos", "pr", "list", "--status", opts.status or "active", "--top", tostring(opts.top) }
	if opts.repo then
		az_args[#az_args + 1] = "--repository"
		az_args[#az_args + 1] = opts.repo
	end

	client.run(az_args, {
		on_success = function(prs)
			prs = prs or {}
			local function render(list)
				if #list == 0 then
					vim.notify("ado: no pull requests match", vim.log.levels.WARN)
					return
				end
				cache.set("prs", project_key(), vim.tbl_map(function(pr)
					return tostring(pr.pullRequestId)
				end, list))
				local items = {}
				for _, pr in ipairs(list) do
					items[#items + 1] = { text = pr_line(pr), pr = pr }
				end
				ui.pick({
					prompt = "Pull requests  (CR: details · C-o: open in browser)",
					items = items,
					on_choice = function(item)
						-- re-fetch the authoritative PR (like :AdoPullRequestShow), then render
						client.run({ "repos", "pr", "show", "--id", tostring(item.pr.pullRequestId) }, {
							no_project = true, -- pr show takes --org but not --project
							on_success = function(pr)
								if type(pr) ~= "table" then
									vim.notify("ado: unexpected pull request payload", vim.log.levels.ERROR)
									return
								end
								M.render_pr(pr)
							end,
						})
					end,
					actions = {
						["<C-o>"] = function(item)
							vim.ui.open(M.pr_url(item.pr))
						end,
					},
				})
			end

			if not opts.mine then
				render(prs)
				return
			end
			M.my_email(function(email)
				if not email then
					render(prs)
					return
				end
				local mine = {}
				for _, pr in ipairs(prs) do
					local creator = pr.createdBy or {}
					if (creator.uniqueName or ""):lower() == email:lower()
						or (creator.displayName or ""):lower() == email:lower() then
						mine[#mine + 1] = pr
					end
				end
				render(mine)
			end)
		end,
	})
end

--- Render the pull request details float.
function M.render_pr(pr)
	local creator = pr.createdBy or {}
	local lines = {}
	lines[#lines + 1] = string.format("#%s  [%s]  %s",
		tostring(pr.pullRequestId), tostring(pr.status or "?"), tostring(pr.title or ""))
	lines[#lines + 1] = string.rep("─", math.min(72, vim.o.columns - 4))
	lines[#lines + 1] = "Creator:     " .. tostring(creator.displayName or creator.uniqueName or "?")
	lines[#lines + 1] = "Source:      " .. tostring(pr.sourceRefName or "?")
	lines[#lines + 1] = "Target:      " .. tostring(pr.targetRefName or "?")
	if type(pr.repository) == "table" and pr.repository.name then
		lines[#lines + 1] = "Repository:  " .. pr.repository.name
	end
	if pr.description and pr.description ~= "" then
		lines[#lines + 1] = "Description: " .. util.truncate(util.field_text(pr.description):gsub("%s+", " "), 200)
	end
	lines[#lines + 1] = ""
	lines[#lines + 1] = "q: close · o/<CR>: open in browser"
	local url = M.pr_url(pr)
	ui.float("Pull request #" .. tostring(pr.pullRequestId), lines, {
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

--- :AdoPullRequestShow <id>
function M.cmd_pr_show(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoPullRequestShow <id>", vim.log.levels.WARN)
		return
	end
	local id = args[1]
	client.run({ "repos", "pr", "show", "--id", id }, {
		no_project = true, -- pr show takes --org but not --project
		on_success = function(pr)
			if type(pr) ~= "table" then
				vim.notify("ado: unexpected pull request payload", vim.log.levels.ERROR)
				return
			end
			M.render_pr(pr)
		end,
	})
end

--- :AdoPullRequestCheckout <id>
function M.cmd_pr_checkout(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoPullRequestCheckout <id>  (run inside the repository)", vim.log.levels.WARN)
		return
	end
	local id = args[1]
	client.run({ "repos", "pr", "checkout", "--id", id }, {
		no_context = true, -- pr checkout accepts neither flag; relies on az auto-detect
		on_success = function()
			vim.notify("ado: checked out source branch of PR #" .. id, vim.log.levels.INFO)
		end,
	})
end

local VOTE_VALUES = { "approve", "approve-with-suggestions", "reject", "reset", "wait-for-author" }

--- :AdoPullRequestVote <id>
function M.cmd_pr_vote(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoPullRequestVote <id>", vim.log.levels.WARN)
		return
	end
	local id = args[1]
	vim.ui.select(VOTE_VALUES, { prompt = "Vote on PR #" .. id .. ":" }, function(vote)
		if vote == nil then
			return
		end
		client.run({ "repos", "pr", "set-vote", "--id", id, "--vote", vote }, {
			no_project = true, -- set-vote takes --org but not --project
			on_success = function()
				vim.notify("ado: vote '" .. vote .. "' recorded on PR #" .. id, vim.log.levels.INFO)
			end,
		})
	end)
end

--- :AdoBranches [repo]
function M.cmd_branches(args)
	if not client.ensure_context({ "project" }) then
		return
	end
	local repo = args[1]

	---@param repo_name string
	local function fetch(repo_name)
		client.run({ "repos", "ref", "list", "--repository", repo_name, "--filter", "refs/heads/" }, {
			on_success = function(refs)
				refs = refs or {}
				local names = {}
				for _, r in ipairs(refs) do
					local name = tostring(r.name or ""):gsub("^refs/heads/", "")
					if name ~= "" then
						names[#names + 1] = name
					end
				end
				if #names > 0 then
					cache.set("branches", repo_name, names)
				end
				if #names == 0 then
					vim.notify("ado: no branches found for '" .. repo_name .. "'", vim.log.levels.WARN)
					return
				end
				local items = {}
				for _, n in ipairs(names) do
					items[#items + 1] = { text = n }
				end
				ui.pick({
					prompt = "Branches (" .. repo_name .. ")  (CR: copy name)",
					items = items,
					on_choice = function(item)
						vim.fn.setreg("+", item.text)
						vim.notify("ado: copied '" .. item.text .. "'", vim.log.levels.INFO)
					end,
				})
			end,
		})
	end

	if repo then
		fetch(repo)
		return
	end
	local ctx = client.context()
	if ctx.repo then
		fetch(ctx.repo)
		return
	end
	M.ensure_list(function(list)
		if #list == 0 then
			vim.notify("ado: no repositories in this project", vim.log.levels.WARN)
			return
		end
		if #list == 1 then
			fetch(list[1].name)
			return
		end
		local items = {}
		for _, r in ipairs(list) do
			items[#items + 1] = { text = r.name, repo = r }
		end
		ui.pick({
			prompt = "Repository?",
			items = items,
			on_choice = function(item)
				fetch(item.repo.name)
			end,
		})
	end)
end

return M