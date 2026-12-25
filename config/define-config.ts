export interface DiscordAutoMuteConfig {
  /** Show live Discord mute/deafen icon and quick-toggle menu in the macOS menu bar. */
  showMenuBarIcon?: boolean;
  /** Only mute when Discord itself has an active microphone stream (i.e. you're in a voice call). */
  requireDiscordMicActive?: boolean;
  /** Debounce delay (ms) after mic capture stops before unmuting Discord. */
  releaseDelayMs?: number;
  /** Bundle ID prefixes identifying Discord processes. */
  discordBundlePrefixes?: string[];
  /** Bundle ID prefixes of transcription/dictation apps that trigger auto-mute. */
  triggerBundlePrefixes?: string[];
  /** Optional case-insensitive process name substrings for binaries without a bundle ID. */
  triggerProcessNames?: string[];
}

export interface ResolvedDiscordAutoMuteConfig {
  showMenuBarIcon: boolean;
  requireDiscordMicActive: boolean;
  releaseDelayMs: number;
  discordBundlePrefixes: string[];
  triggerBundlePrefixes: string[];
  triggerProcessNames: string[];
}

export const defaultConfig: ResolvedDiscordAutoMuteConfig = {
  showMenuBarIcon: true,
  requireDiscordMicActive: true,
  releaseDelayMs: 250,
  discordBundlePrefixes: ["com.hnc.Discord"],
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
};

export function defineConfig(
  config: DiscordAutoMuteConfig,
): ResolvedDiscordAutoMuteConfig {
  return {
    ...defaultConfig,
    ...config,
  };
}
