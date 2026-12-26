local opts = { noremap = true, silent = true }
vim.keymap.set('n', '<space>xf', vim.diagnostic.open_float,
	vim.tbl_extend('force', opts, { desc = 'Open diagnostic float' }))
vim.keymap.set('n', '<space>xl', vim.diagnostic.setloclist, vim.tbl_extend('force', opts, { desc = 'Set loclist' }))
vim.keymap.set('x', '<Space>', '<Nop>', { silent = true })

-- Format
vim.keymap.set('n', '<leader>fa', 'gg0vG$gq', { desc = 'Format all' })
vim.keymap.set('n', '<leader>fp', 'gqip', { desc = 'Format paragraph' })
vim.keymap.set('v', '<leader>fs', 'ggVGgq', { desc = 'Format selection' })

-- Previous Next
vim.keymap.set('n', '[w', '<C-w>W', vim.tbl_extend('force', opts, { desc = 'Previous window' }))
vim.keymap.set('n', ']w', '<C-w>w', vim.tbl_extend('force', opts, { desc = 'Next window' }))
local function jump_diagnostic(count)
	return function()
		vim.diagnostic.jump({
			count = count,
			on_jump = function(_, bufnr)
				vim.diagnostic.open_float({ bufnr = bufnr, scope = 'cursor', focus = false })
			end,
		})
	end
end
vim.keymap.set('n', '[d', jump_diagnostic(-1), vim.tbl_extend('force', opts, { desc = 'Previous diagnostic' }))
vim.keymap.set('n', ']d', jump_diagnostic(1), vim.tbl_extend('force', opts, { desc = 'Next diagnostic' }))
vim.keymap.set('n', '[b', ':bprevious<CR>', vim.tbl_extend('force', opts, { desc = 'previous buffer' }))
vim.keymap.set('n', ']b', ':bnext<CR>', vim.tbl_extend('force', opts, { desc = 'Next buffer' }))

-- Terminal mode: Esc exits to normal mode (never passes through to terminal)
vim.keymap.set('t', '<Esc>', [[<C-\><C-n>]], vim.tbl_extend('force', opts, { desc = 'Exit terminal mode' }))
