return {
	"folke/snacks.nvim",
	lazy = false,
	priority = 1000,
	opts = function(_, opts)
		return vim.tbl_deep_extend("force", opts or {}, {
			notifier = {
				enabled = true,
				timeout = 4000,
				style = "compact",
				top_down = false,
			},
			words = {
			},
			picker = {
				-- UI configuration
				layout = { preset = "default" },
				icons = {
					files = { enabled = true },
					git = { enabled = true },
				},
				-- Configure sources to modify how LSP symbols work
				sources = {},

				actions = require("trouble.sources.snacks").actions,

				win = {
					input = {
						keys = {
							["<c-t>"] = {
								"trouble_open",
								mode = { "n", "i" },
							},
							["<A-v>"] = {
								function(picker, item)
									if item then
										local cur_win = vim.api
										    .nvim_get_current_win()
										vim.cmd("vsplit")
										if item.file then
											vim.cmd("edit " .. item.file)
										end
										vim.api.nvim_set_current_win(cur_win)
									end
								end,
								mode = { "n", "i" },
								desc = "Vertical split and stay",
							},
							["<C-y>"] = {
								function(picker)
									local items = picker:selected({ fallback = true })
									for _, item in ipairs(items) do
										if item.file then
											vim.cmd("ClaudeCodeAdd " .. vim.fn.fnameescape(item.file))
										end
									end
									picker:close()
								end,
								mode = { "n", "i" },
								desc = "Send to Claude Code",
							},
						},
					},
				},
			},
			dim = {
			},
			toggle = {
			},
		})
	end,
	keys = function()
		local snacks = require("snacks")

		return {
			-- Quick access
			{ "<D-p>",      function() snacks.picker.smart() end,      desc = "Smart Find Files" },

			-- Jump group (matching your <Leader>j group)
			{ "<leader>jf", function() snacks.picker.files() end,      desc = "Jump to File" },
			{ "<leader>jb", function() snacks.picker.git_status() end, desc = "Jump to Changed Files" },
			{ "<leader>jk", function() snacks.picker.keymaps() end,    desc = "Jump to Keymap" },

			{ "<leader>jm", function() snacks.picker.lsp_symbols() end, desc = "Jump to Method" },
			{ "<leader>jw",  function() snacks.picker.lsp_workspace_symbols() end, desc = "Jump to Workspace Symbol" },
			{ "<leader>jg",  function() snacks.picker.grep({ live = true }) end,   desc = "Jump to Text (Grep)" },
			{ "<leader>jr",  function() snacks.picker.recent() end,                desc = "Jump to Recent" },
			{ "<leader>jh",  function() snacks.picker.help() end,                  desc = "Jump to Help" },

			-- Git group (matching your <Leader>g group)
			{ "<leader>jib", function() snacks.picker.git_branches() end,          desc = "Git Branches" },
			{ "<leader>jil", function() snacks.picker.git_log() end,               desc = "Git Log" },
			{ "<leader>jiL", function() snacks.picker.git_log_line() end,          desc = "Git Log (Current Line)" },
			{ "<leader>jis", function() snacks.picker.git_status() end,            desc = "Git Status" },
			{ "<leader>jif", function() snacks.picker.git_files() end,             desc = "Git Files" },

			-- Search/Symbol group
			{ "<leader>jsb", function() snacks.picker.buffers() end,               desc = "Search Buffers" },
			{ "<leader>jsd", function() snacks.picker.diagnostics() end,           desc = "Search Diagnostics" },
			{ "<leader>jsg", function() snacks.picker.grep({ live = true }) end,   desc = "Search Text (Grep)" },
			{ "<leader>jsr", function() snacks.picker.resume() end,                desc = "Search Resume" },

			-- LSP related (can be triggered with standard gd, gr, etc.)
			{ "gd",          function() snacks.picker.lsp_definitions() end,       desc = "Goto Definition" },
			{ "gr",          function() snacks.picker.lsp_references() end,        desc = "Goto References" },
			{ "gI",          function() snacks.picker.lsp_implementations() end,   desc = "Goto Implementation" },

			-- Window
			{ "<C-w>z",      function() snacks.zen.zoom() end,                     desc = "Zoom window" },
		}
	end,
	init = function()
		vim.api.nvim_create_autocmd("User", {
			pattern = "VeryLazy",
			callback = function()
				local snacks = require("snacks")
				snacks.toggle.dim():map("<leader>ud")
				snacks.toggle.inlay_hints():map("<leader>uh")
			end,
		})
	end,
}
