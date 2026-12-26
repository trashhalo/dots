return {
	"ray-x/go.nvim",
	dependencies = { -- optional packages
		"ray-x/guihua.lua",
		"neovim/nvim-lspconfig",
		"romus204/tree-sitter-manager.nvim",
	},
	config = function()
		require("go").setup({
			lsp_cfg = true,
			-- these need nvim-treesitter, and show a notice without it
			textobjects = false,
		})

		local format_sync_grp = vim.api.nvim_create_augroup("goimports", {})
		vim.api.nvim_create_autocmd("BufWritePre", {
			pattern = "*.go",
			callback = function()
				require('go.format').goimports()
			end,
			group = format_sync_grp,
		})
	end,
	ft = { "go", 'gomod' },
	build = ':lua require("go.install").update_all_sync()',
}
