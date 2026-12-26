return {
	dir = vim.fn.stdpath("config") .. "/peekdocs.nvim",
	dependencies = { "folke/snacks.nvim" },
	opts = {},
	keys = {
		{
			"<leader>k",
			function()
				require("peekdocs").show()
			end,
			ft = { "go", "python", "javascript", "javascriptreact", "typescript", "typescriptreact", "terraform", "terraform-vars" },
			desc = "Show documentation",
		},
	},
}
