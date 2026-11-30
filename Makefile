.PHONY: test checkhealth

test:
	./scripts/test.sh

checkhealth:
	nvim --headless -u NONE --cmd "set rtp+=." -c "checkhealth nuxifier" -c 'lua vim.wait(3000, function() return #vim.api.nvim_buf_get_lines(0, 0, -1, false) > 5 end); for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do io.stdout:write(l .. "\n") end; io.stdout:flush()' -c "qa!"
