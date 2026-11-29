// 60 seconds (3,600 frames at 60 fps) of continuous, Apple-keynote-inspired
// kinetic sizzle reel — hard smash cuts, dark/light polarity flips, stomp
// typography, and macro 3D UI dives synced to the 1:40 Electric Dreams score.
export const CATALOG_SECONDS = 60;

export const BEATS = {
  opener: [0, 270],
  split: [270, 630],
  hints: [630, 930],
  redact: [930, 1230],
  filesMontage: [1230, 1590],
  browserHero: [1590, 2070],
  aiDecide: [2070, 2400],
  fork: [2400, 2730],
  diffApprove: [2730, 3090],
  neverLost: [3090, 3330],
  kaleidoscope: [3330, 3600],
} as const;
