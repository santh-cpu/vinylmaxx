// ONE shared palette for every sprite, cover and UI colour. Change it here, nowhere else.
// 32 colours: 4 ramps of 4 hues + neutrals. Index into it, never hardcode hex in drawing code.
const PALETTE = [
  '#14101f', '#2a2140', '#4a3b6b', '#7a6aa3',   // 0-3   night purple ramp
  '#1c3a5e', '#2f6fb0', '#5fb0f0', '#b4e3ff',   // 4-7   blue ramp
  '#17503d', '#2f9a6a', '#6fdc8f', '#c8f7b0',   // 8-11  green ramp
  '#5e1f2b', '#b8323f', '#ff6b5e', '#ffc2a8',   // 12-15 red/coral ramp
  '#6b4a12', '#c98a1b', '#ffc83d', '#fff0a0',   // 16-19 amber ramp
  '#5a1f6b', '#a33fb8', '#e96bf0', '#ffc6fb',   // 20-23 magenta ramp
  '#0b0b0f', '#3a3a46', '#6e6e80', '#a8a8b8',   // 24-27 greys
  '#d9d9e4', '#f4f4fa', '#8a5a3a', '#c9955f',   // 28-31 light + wood
];
const RARITY_COLOR = { common: 27, uncommon: 10, rare: 6, grail: 22 };
const COND_LABEL = { mint: 'MINT', vg_plus: 'VG+', vg: 'VG', good: 'GOOD', poor: 'POOR' };
