local capabilities = vim.lsp.protocol.make_client_capabilities()
capabilities.textDocument.foldingRange = {
	dynamicRegistration = false,
	lineFoldingOnly = true
}

return {
	"neovim/nvim-lspconfig",
	dependencies = {
		"lukas-reineke/lsp-format.nvim"
	},
	config = function()
		local lsp_format = require('lsp-format')
		lsp_format.setup {}
		vim.lsp.config('lua_ls', {
			settings = {
				Lua = {
					diagnostics = {
						globals = { 'vim', 'require' }
					}
				}
			},
			on_attach = lsp_format.on_attach
		})
		vim.lsp.config('yamlls', {
			capabilities = capabilities,
			settings = {
				yaml = {
					schemas = {
						kubernetes = "k8s-*.yaml",
						["http://json.schemastore.org/github-workflow"] = ".github/workflows/*",
						["http://json.schemastore.org/github-action"] = ".github/action.{yml,yaml}",
						["http://json.schemastore.org/ansible-stable-2.9"] = "roles/tasks/**/*.{yml,yaml}",
						["http://json.schemastore.org/prettierrc"] = ".prettierrc.{yml,yaml}",
						["http://json.schemastore.org/kustomization"] = "kustomization.{yml,yaml}",
						["http://json.schemastore.org/chart"] = "Chart.{yml,yaml}",
						["http://json.schemastore.org/circleciconfig"] = ".circleci/**/*.{yml,yaml}",
						["https://render.com/schema/render.yaml.json"] = "render.yaml",
					}
				}
			}
		})
		vim.lsp.config('tailwindcss', {
			filetypes = { "html", "css", "scss", "javascript", "javascriptreact", "typescript", "typescriptreact", "templ" },
			init_options = { userLanguages = { templ = "html" } },
		})

		vim.lsp.config('ts_ls', {
			init_options = {
				tsserver = {
					-- used when a project has no node_modules; mise installs it
					fallbackPath = vim.fs.normalize("~/.local/share/mise/installs/npm-typescript/5.9/node_modules/typescript/lib"),
				},
			},
		})

		vim.lsp.config('buf_ls', {
			on_attach = lsp_format.on_attach
		})

		vim.lsp.enable({ 'lua_ls', 'yamlls', 'ts_ls', 'tailwindcss', 'terraformls', 'templ', 'buf_ls' })

		-- Disable semantic tokens for protobuf files
		vim.api.nvim_create_autocmd("LspAttach", {
			callback = function(args)
				local client = vim.lsp.get_client_by_id(args.data.client_id)
				local bufnr = args.buf
				local ft = vim.bo[bufnr].filetype
				if ft == "proto" and client and client.server_capabilities.semanticTokensProvider then
					client.server_capabilities.semanticTokensProvider = nil
				end
			end,
		})
	end
}
