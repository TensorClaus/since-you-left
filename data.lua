-- Hotkey that opens and closes the list. Players can rebind it under Settings > Controls > Mods.
data:extend{{
  type = "custom-input",
  name = "since-you-left-toggle",
  key_sequence = "CONTROL + SHIFT + L",
  consuming = "none",
  action = "lua",
}}
