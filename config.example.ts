import { defineConfig } from "./define-config";

export default defineConfig({
  showMenuBarIcon: true,
  requireDiscordMicActive: true,
  releaseDelayMs: 250,
  discordBundlePrefixes: [
    "com.hnc.Discord",
  ],
  triggerBundlePrefixes: [
    "com.electron.wispr-flow",
    "com.openai.",
    "com.anthropic.claudefordesktop",
    "com.t3tools.t3code",
    "com.google.antigravity",
    "com.apple.SpeechRecognitionCore",
    "com.apple.DictationIM",
    "com.apple.assistantd",
  ],
  triggerProcessNames: [],
});
