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

local function strip_refs(branch)
	return tostring(branch or ""):gsub("^refs/heads/", "")
end

--- Final confirmation gate before a pull request is created: shows the repo,
--- source/target branches, title, description and flags. y/<CR> creates it,
--- n re-enters the prompts, q/<Esc> cancels.
local function confirm_and_create(repo_name, source, target, title, description, draft, auto_complete)
	local lines = {}
	lines[#lines + 1] = "Repository:  " .. repo_name
	lines[#lines + 1] = "Source:      " .. source
	lines[#lines + 1] = "Target:      " .. target
	lines[#lines + 1] = "Title:       " .. title
	if description ~= "" then
		lines[#lines + 1] = "Description: " .. description
	end
	lines[#lines + 1] = "Draft:         " .. (draft and "yes" or "no")
	lines[#lines + 1] = "Auto-complete: " .. (auto_complete and "yes" or "no")
	lines[#lines + 1] = ""
	lines[#lines + 1] = "y/CR: create PR · n: re-enter fields · q/Esc: cancel"

	local win
	local function close()
		if win and vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end
	_, win = ui.float("Confirm pull request", lines, {
		keymaps = {
			["y"] = function()
				close()
				M.create(repo_name, source, target, title, description, draft, auto_complete)
			end,
			["<CR>"] = function()
				close()
				M.create(repo_name, source, target, title, description, draft, auto_complete)
			end,
			["n"] = function()
				close()
				M.prompt_create(repo_name, source, target, draft, auto_complete)
			end,
		},
	})
end

--- Prompt for title/description (branches are already chosen), then confirm.
function M.prompt_create(repo_name, source, target, draft, auto_complete)
	local git = require("ado.git")
	local default_title = git.commit_subject("HEAD") or ""
	vim.ui.input({ prompt = "Title: ", default = default_title }, function(title)
		if title == nil then
			return
		end
		title = title:gsub("^%s+", ""):gsub("%s+$", "")
		if title == "" then
			vim.notify("ado: title is required", vim.log.levels.WARN)
			return
		end
		vim.ui.input({ prompt = "Description (empty to skip): " }, function(description)
			if description == nil then
				return
			end
			confirm_and_create(repo_name, source, target, title, description, draft, auto_complete)
		end)
	end)
end

--- Prompt for source/target branches (defaults: current branch, repo default
--- branch), then title/description, then confirm.
function M.create_interactive(repo_name, source_arg, target_arg, draft, auto_complete)
	local git = require("ado.git")
	local current = git.current_branch()
	if current == nil or current == "HEAD" then
		current = nil
	end
	vim.ui.input({ prompt = "Source branch: ", default = source_arg or current or "" }, function(source)
		if source == nil then
			return
		end
		source = source:gsub("^%s+", ""):gsub("%s+$", "")
		if source == "" then
			vim.notify("ado: source branch is required", vim.log.levels.WARN)
			return
		end
		M.ensure_list(function(list)
			local default_target = target_arg or ""
			if default_target == "" then
				for _, r in ipairs(list) do
					if r.name == repo_name then
						default_target = strip_refs(r.defaultBranch)
						break
					end
				end
			end
			vim.ui.input({ prompt = "Target branch: ", default = default_target }, function(target)
				if target == nil then
					return
				end
				target = target:gsub("^%s+", ""):gsub("%s+$", "")
				if target == "" then
					vim.notify("ado: target branch is required", vim.log.levels.WARN)
					return
				end
				M.prompt_create(repo_name, source, target, draft, auto_complete)
			end)
		end)
	end)
end

--- Create a pull request for a resolved repository.
function M.create(repo_name, source, target, title, description, draft, auto_complete)
	local az_args = {
		"repos", "pr", "create",
		"--repository", repo_name,
		"--source-branch", source,
		"--target-branch", target,
		"--title", title,
	}
	if description ~= "" then
		az_args[#az_args + 1] = "--description"
		az_args[#az_args + 1] = description
	end
	if draft then
		az_args[#az_args + 1] = "--draft"
		az_args[#az_args + 1] = "true"
	end
	if auto_complete then
		az_args[#az_args + 1] = "--auto-complete"
		az_args[#az_args + 1] = "true"
	end
	client.run(az_args, {
		on_success = function(pr)
			if type(pr) ~= "table" then
				vim.notify("ado: unexpected pull request payload", vim.log.levels.ERROR)
				return
			end
			cache.invalidate("prs")
			vim.notify("ado: created PR #" .. tostring(pr.pullRequestId), vim.log.levels.INFO)
			M.render_pr(pr)
		end,
	})
end

--- :AdoPullRequestCreate [source] [target] [--repo <name>] [--draft] [--auto-complete]
function M.cmd_pr_create(args)
	if not client.ensure_context({ "project" }) then
		return
	end
	local opts = { draft = false, auto_complete = false, repo = nil, positional = {} }
	local i = 1
	while i <= #args do
		local a = args[i]
		if a == "--draft" then
			opts.draft = true
		elseif a == "--auto-complete" then
			opts.auto_complete = true
		elseif a == "--repo" then
			i = i + 1
			opts.repo = args[i]
		elseif a:match("^%-%-repo=") then
			opts.repo = a:match("^%-%-repo=(.*)$")
		else
			opts.positional[#opts.positional + 1] = a
		end
		i = i + 1
	end
	local source_arg, target_arg = opts.positional[1], opts.positional[2]

	local function with_repo(repo_name)
		M.create_interactive(repo_name, source_arg, target_arg, opts.draft, opts.auto_complete)
	end

	if opts.repo then
		with_repo(opts.repo)
		return
	end
	local ctx = client.context()
	if ctx.repo then
		with_repo(ctx.repo)
		return
	end
	M.ensure_list(function(list)
		if #list == 0 then
			vim.notify("ado: no repositories in this project", vim.log.levels.WARN)
			return
		end
		if #list == 1 then
			with_repo(list[1].name)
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
				with_repo(item.repo.name)
			end,
		})
	end)
end

--- Final confirmation gate before a pull request is completed.
local function confirm_complete(pr, squash, delete_branch, msg)
	local lines = {}
	lines[#lines + 1] = string.format("#%s  %s", tostring(pr.pullRequestId), tostring(pr.title or ""))
	lines[#lines + 1] = "Source:  " .. strip_refs(pr.sourceRefName)
	lines[#lines + 1] = "Target:  " .. strip_refs(pr.targetRefName)
	lines[#lines + 1] = ""
	lines[#lines + 1] = "Squash:               " .. (squash and "yes" or "no")
	lines[#lines + 1] = "Delete source branch: " .. (delete_branch and "yes" or "no")
	if msg ~= "" then
		lines[#lines + 1] = "Merge message:        " .. msg
	end
	lines[#lines + 1] = ""
	lines[#lines + 1] = "y/CR: complete PR · n: re-enter options · q/Esc: cancel"

	local win
	local function close()
		if win and vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end
	end
	_, win = ui.float("Complete pull request #" .. tostring(pr.pullRequestId), lines, {
		keymaps = {
			["y"] = function()
				close()
				M.complete(pr, squash, delete_branch, msg)
			end,
			["<CR>"] = function()
				close()
				M.complete(pr, squash, delete_branch, msg)
			end,
			["n"] = function()
				close()
				M.prompt_complete(pr)
			end,
		},
	})
end

--- Prompt for merge options (squash, delete source branch, merge message),
--- then confirm before completing.
function M.prompt_complete(pr)
	vim.ui.select({ "yes", "no" }, { prompt = "Squash merge commits?" }, function(squash_choice)
		if squash_choice == nil then
			return
		end
		local squash = squash_choice == "yes"
		vim.ui.select({ "yes", "no" }, { prompt = "Delete source branch after completion?" }, function(del_choice)
			if del_choice == nil then
				return
			end
			local delete_branch = del_choice == "yes"
			vim.ui.input({ prompt = "Merge commit message (empty to skip): " }, function(msg)
				if msg == nil then
					return
				end
				confirm_complete(pr, squash, delete_branch, msg)
			end)
		end)
	end)
end

--- Complete (merge) a resolved pull request.
function M.complete(pr, squash, delete_branch, msg)
	local id = tostring(pr.pullRequestId)
	local az_args = { "repos", "pr", "update", "--id", id, "--status", "completed" }
	if squash then
		az_args[#az_args + 1] = "--squash"
		az_args[#az_args + 1] = "true"
	end
	if delete_branch then
		az_args[#az_args + 1] = "--delete-source-branch"
		az_args[#az_args + 1] = "true"
	end
	if msg ~= "" then
		az_args[#az_args + 1] = "--merge-commit-message"
		az_args[#az_args + 1] = msg
	end
	client.run(az_args, {
		no_project = true, -- pr update takes --org but not --project
		on_success = function()
			cache.invalidate("prs")
			vim.notify("ado: completing PR #" .. id .. "…", vim.log.levels.INFO)
		end,
	})
end

--- :AdoPullRequestComplete <id>
function M.cmd_pr_complete(args)
	if #args == 0 or not args[1]:match("^%d+$") then
		vim.notify("usage: :AdoPullRequestComplete <id>", vim.log.levels.WARN)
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
			M.prompt_complete(pr)
		end,
	})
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