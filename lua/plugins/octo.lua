-- Octo tweaks on top of LazyVim's util.octo extra.
-- Review stacks from the worktree that holds them: with use_local_fs, the right
-- side of a review diff is the real file (editable, LSP, :w saves) whenever the
-- current branch is the PR's head branch.
return {
  "pwntester/octo.nvim",
  opts = {
    use_local_fs = true,
  },
  keys = {
    { "<leader>gv", "<cmd>Octo review<CR>", desc = "Review PR for current branch (Octo)" },
    { "<leader>gm", "<cmd>Octo search is:pr is:open author:@me<CR>", desc = "My open PRs (Octo)" },
    { "<leader>gn", "<cmd>Octo search is:pr is:open review-requested:@me<CR>", desc = "PRs needing my review (Octo)" },
  },
  config = function(_, opts)
    require("octo").setup(opts)
    require("config.octo_attach").setup()
  end,
}
