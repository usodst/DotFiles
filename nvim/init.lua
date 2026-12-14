-- Globals
vim.g.mapleader = " "
vim.g.maplocalleader = " "
vim.g.have_nerd_font = true
vim.g.load_lsp = true

-- Options
vim.opt.breakindent = true
vim.opt.clipboard = "unnamedplus"
vim.opt.foldlevelstart = 99
vim.opt.hlsearch = true
vim.opt.ignorecase = true
vim.opt.inccommand = "split"
vim.opt.list = true
vim.opt.listchars = { tab = "» ", trail = "·", nbsp = "␣" }
vim.opt.number = true
vim.opt.relativenumber = true
vim.opt.scrolloff = 10
vim.opt.shiftwidth = 4
vim.opt.showmode = false
vim.opt.signcolumn = "yes"
vim.opt.smartcase = true
vim.opt.spell = true
vim.opt.splitbelow = true
vim.opt.splitright = true
vim.opt.swapfile = false
vim.opt.tabstop = 4
vim.opt.termguicolors = true
vim.opt.timeoutlen = 300
vim.opt.undofile = true
vim.opt.updatetime = 250
vim.opt.winborder = "rounded"

-- Plugins
require("plugins")

-- Disable LSP Logging
vim.lsp.log.set_level("OFF")

-- Mappings
require("mappings")

-- Autocmds
vim.api.nvim_create_autocmd("TextYankPost", {
	desc = "Highlight when yanking (copying) text",
	group = vim.api.nvim_create_augroup("kickstart-highlight-yank", { clear = true }),
	callback = function()
		vim.hl.hl_op({higroup="Visual", timeout=300})
	end,
})

vim.api.nvim_create_autocmd("TermOpen", {
	desc = "Disable spell checking in terminal buffers",
	group = vim.api.nvim_create_augroup("kickstart-disable-spell-in-terminal", { clear = true }),
	callback = function()
		vim.opt_local.spell = false
	end,
})

-- File type detection
vim.filetype.add({
	extension = {
		tf = "terraform",
	},
	filename = {
		["[d|D]ocker[Ff]ile"] = "dockerfile",
	},
})

vim.cmd.colorscheme("default")

-- Azure DevOps integration (:AdoHelp for the command reference)
require("ado").setup()
