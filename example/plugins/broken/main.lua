-- Misbehaves on purpose: the host and other plugins must keep working.

host.on("message", function(msg)
  if msg.text == "hi" then
    -- Stopped by the instruction limit.
    while true do pcall(function() while true do end end) end
  elseif msg.text == "!weather Berlin" then
    -- Never leaves C code: only killing the process helps.
    string.rep("", 1e15)
  end
  host.storage.set("x", 1) -- permission was not requested
end)
