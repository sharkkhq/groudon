-- user/startup.lua — Default Ruby workspace startup script
-- Loaded at shell boot from disk startup.lua (if present) or built-in fallback.

print("[startup.lua] Lua workspace ready")

-- Helper: display active panes and uptime in milliseconds.
global function info()
    local panes = pane_count()
    local up_ms = uptime_ms()
    print("panes=" .. tostring(panes) .. " uptime_ms=" .. tostring(up_ms))
end

global function banner()
    print("Ruby Workspace")
    info()
end
