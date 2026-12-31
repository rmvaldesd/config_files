return {
    "kdheepak/lazygit.nvim",
    cmd = {
        "LazyGit",
        "LazyGitConfig",
        "LazyGitCurrentFile",
        "LazyGitFilter",
        "LazyGitFilterCurrentFile",
    },
    -- optional for floating window border decoration
    dependencies = {
        "nvim-lua/plenary.nvim",
    },
    -- setting the keybinding for LazyGit with 'keys' is recommended in
    -- order to load the plugin when the command is run for the first time
    keys = {
        { "<leader>lg", "<cmd>LazyGit<cr>", desc = "LazyGit" }
    },
    init = function()
        -- When LazyGit switches to another worktree (Worktrees tab: Enter),
        -- follow it: change cwd and repoint open buffers to the same files
        -- in the new worktree (lazygit.nvim handles the buffer rewiring).
        vim.g.lazygit_worktree_switch = 1
    end,
}
