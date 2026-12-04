-- Rex config. Reload with `rex config reload` after editing.

-- Every new tab starts a fresh Copilot session. It is typed into an interactive
-- shell, so the shell's PATH applies and a shell remains when Copilot exits.
rex.action{
  name  = "copilot_tab",
  title = "New Tab with Copilot",
  run   = function(ctx, args)
    local options = { initial_input = "copilot\n" }
    if ctx.block_id then
      local r = rex.block.call("com.superlogical.terminal", "pwd", { block_id = ctx.block_id })
      if r and r.pwd and r.pwd ~= "" then options.cwd = r.pwd end
    end
    local _, err = rex.session.new_window{
      layout = rex.layout.block{ flavor = "com.superlogical.terminal.shell", options = options },
    }
    if err ~= nil then error(err, 0) end
  end,
}

rex.bind("cmd+t", "copilot_tab")
-- A plain shell tab stays one key away.
rex.bind("cmd+alt+t", "client.tab.new")
