-- gitlab.nvim: create, review, approve, and merge GitLab MRs from inside Neovim.
-- https://github.com/harrisoncramer/gitlab.nvim
--
-- Global keymaps all live under the `gl` prefix (see `:h gitlab.nvim.keybindings`):
--   glc   choose an MR to review (checks out its branch, opens the diff view)
--   glS   start reviewing the MR of the currently checked-out branch
--   gls   show / edit the MR title + description (the "summary" view)
--   glC   create an MR for the current branch
--   glp   pipeline jobs (press ZZ to retry, ZA to open a job log)
--   gld   toggle the discussions panel   ·   gln  add a note (MR-level comment)
--   glA / glR   approve / revoke approval   ·   glM  merge (glm = auto-merge)
--   glrr / glrs / glrf   rebase on the server (skip CI / force)
--   gl<C-R>  reload the MR from GitLab   ·   glD  draft vs live mode
--   glP   publish all drafts   ·   glu  copy MR URL   ·   glo  open MR in browser
--
-- While focused in a plugin window, `g?` shows the keys for that window.
--
-- Authentication: this config prefers the token already stored by the `glab`
-- CLI (plaintext `token:` under hosts.gitlab.com in ~/.config/glab-cli/config.yml),
-- so there is no second copy of the secret in the dotfiles. If `glab` has no
-- token, it falls back to the plugin's own defaults: the `GITLAB_TOKEN` env var,
-- or a `.gitlab.nvim` file in the project root (`auth_token=<token>`).
-- gitlab.com is the default host, so `GITLAB_URL` is not needed here.
-- The token is a personal access token with the `api` scope.
--
-- The local Go server is built automatically on first load (needs Go >= 1.25.1).
return {
  "harrisoncramer/gitlab.nvim",
  -- `main` is the stable release branch; `develop` is the default and moves faster.
  branch = "main",
  -- Load on startup so the `gl*` global keys are available without opening anything first.
  lazy = false,
  dependencies = {
    "MunifTanjim/nui.nvim",
    -- Maintained fork of diffview.nvim that gitlab.nvim recommends (rename detection
    -- matches GitLab's 30% threshold, marking files as viewed, and live diff reloads).
    "dlyongemallo/diffview-plus.nvim",
    -- Nicer picker for choosing MRs, reviewers, labels, ...
    "stevearc/dressing.nvim",
    "nvim-tree/nvim-web-devicons",
  },
  opts = function()
    -- Read the GitLab token from the `glab` CLI config, so the secret is only
    -- stored in one place. Returns nil when glab is not configured, which lets
    -- the plugin fall back to GITLAB_TOKEN / `.gitlab.nvim`.
    local function glab_token()
      local lines = vim.fn.readfile(vim.fn.expand("~/.config/glab-cli/config.yml"))
      -- glab writes hosts and their fields with different indentation depth;
      -- host blocks are the shallowest indented lines under `hosts:`.
      local in_hosts, host_indent, host, token = false, nil, nil, nil
      for _, line in ipairs(lines) do
        if line:match("^hosts:%s*$") then
          in_hosts = true
        elseif in_hosts then
          local indent, key, value = line:match("^(%s+)([%w%.%-]+):%s*(.-)%s*$")
          if indent then
            local depth = #indent
            if host_indent == nil or depth < host_indent then
              host_indent, host = depth, key
            elseif host == "gitlab.com" and key == "token" and value ~= "" then
              token = value:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
              break
            end
          end
        end
      end
      return token
    end

    local default_auth = require("gitlab.state").default_auth_provider

    return {
      -- Show where the Go server log goes if something fails: `:checkhealth gitlab`
      -- and `:lua require("gitlab").print_settings()` help debug auth/connection issues.
      auth_provider = function()
        local token, url, err = default_auth()
        if token == nil or token == "" then
          token = glab_token()
        end
        return token, url, err
      end,
      connection_settings = {
        remote = "origin",
      },
      discussion_tree = {
        -- The panel shows a custom winbar; lualine would overwrite it, so lualine
        -- disables itself on the `gitlab` filetype (see lualine.lua).
        default_view = "discussions",
        -- Bot comments clutter MRs; drop CI/bot accounts from the tree by username:
        -- blacklist = { "gitlab-bot" },
      },
      choose_merge_request = {
        open_reviewer = true,
      },
      -- Attach files to MR descriptions/comments from here (press ZA in a popup).
      -- attachment_dir = "~/Downloads",
    }
  end,
  config = function(_, opts)
    local gitlab = require("gitlab")
    gitlab.setup(opts)

    -- Ex-commands with the same actions as the `gl*` keymaps, so they show up
    -- in `:` completion. The keymaps stay available too.
    local commands = {
      { "GitLabCreateMR", "Create an MR for the current branch", function() gitlab.create_mr() end },
      { "GitLabReview", "Choose an MR to review", function() gitlab.choose_merge_request() end },
      { "GitLabStartReview", "Start reviewing the MR of the current branch", function() gitlab.review() end },
      { "GitLabSummary", "Show / edit the MR title and description", function() gitlab.summary() end },
      { "GitLabDiscussions", "Toggle the MR discussions panel", function() gitlab.toggle_discussions() end },
      { "GitLabNote", "Add a note (MR-level comment)", function() gitlab.create_note() end },
      { "GitLabApprove", "Approve the MR", function() gitlab.approve() end },
      { "GitLabRevoke", "Revoke MR approval", function() gitlab.revoke() end },
      { "GitLabMerge", "Merge the MR", function() gitlab.merge() end },
      { "GitLabRebase", "Rebase the MR on the server", function() gitlab.rebase() end },
      { "GitLabPipeline", "Show the MR pipeline status", function() gitlab.pipeline() end },
      { "GitLabDraftMode", "Toggle draft / live comment mode", function() gitlab.toggle_draft_mode() end },
      { "GitLabPublishDrafts", "Publish all draft notes", function() gitlab.publish_all_drafts() end },
      { "GitLabReload", "Reload the MR review from GitLab", function() gitlab.reload_review() end },
      { "GitLabClose", "Close the MR review", function() gitlab.close_review() end },
      { "GitLabCopyUrl", "Copy the MR URL to the clipboard", function() gitlab.copy_mr_url() end },
      { "GitLabOpenInBrowser", "Open the MR in the browser", function() gitlab.open_in_browser() end },
    }
    for _, c in ipairs(commands) do
      vim.api.nvim_create_user_command(c[1], c[3], { desc = c[2] })
    end
  end,
}
