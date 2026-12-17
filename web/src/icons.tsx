const paths = {
  headset: "M3 15v-3a9 9 0 0 1 18 0v3M3 15a3 3 0 0 1 3-3h1v9H6a3 3 0 0 1-3-3zM21 15a3 3 0 0 0-3-3h-1v9h1a3 3 0 0 0 3-3z",
  phone: "M8 2h8a2 2 0 0 1 2 2v16a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2zM11 18.5h2",
  monitor: "M4 3.5h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2v-10a2 2 0 0 1 2-2ZM8 21h8m-4-3v3",
  microphone: "M9 5a3 3 0 0 1 6 0v6a3 3 0 0 1-6 0zM5 10v1a7 7 0 0 0 14 0v-1m-7 8v4m-3 0h6",
  storage: "M4 6c0-4 16-4 16 0S4 10 4 6v12c0 4 16 4 16 0V6M4 12c0 4 16 4 16 0",
  wifi: "M2 8.5a15 15 0 0 1 20 0M5.5 12a10 10 0 0 1 13 0M9 15.5a4.6 4.6 0 0 1 6 0M12 19h.01",
  play: "M6.5 5a1 1 0 0 1 1.5-.87l12 7a1 1 0 0 1 0 1.74l-12 7A1 1 0 0 1 6.5 19z",
  stop: "M5 6a1 1 0 0 1 1-1h12a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1z",
  mute: "M3 9h4l5-4v14l-5-4H3zM17 10l5 5m0-5-5 5",
  sound: "M3 9h4l5-4v14l-5-4H3zM16 9a4 4 0 0 1 0 6m3-9a8.5 8.5 0 0 1 0 12",
  moon: "M20.7 14A9 9 0 0 1 10 3.3 9 9 0 1 0 20.7 14Z",
  sun: "M7.5 12a4.5 4.5 0 1 0 9 0 4.5 4.5 0 1 0-9 0M12 2v2m0 16v2M2 12h2m16 0h2M4.9 4.9l1.4 1.4m11.4 11.4 1.4 1.4M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4",
  down: "m6 9 6 6 6-6",
  close: "m6 6 12 12M6 18 18 6",
  sidebar: "M4 4h16a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1ZM9 4v16",
  columns: "M4 4h16a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1ZM3 9h18m-7 0v11",
  switch: "M3 8h17l-4-4m5 12H4l4 4",
  alert: "M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0ZM12 7.5V13m0 3.3v.2",
  retry: "M3 12a9 9 0 1 0 2.65-6.36L3 8M3 3v5h5",
  info: "M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0ZM12 11v5m0-9v.4",
  shield: "M12 2 4 5v6c0 5 3 8 8 11 5-3 8-6 8-11V5zM8.5 11.5l2.5 2.5 4.5-5",
}

export type SymbolName = keyof typeof paths

export function Icon({ name, size = 20 }: {name: SymbolName, size?: number}) {
  const solid = name === 'play' || name === 'stop'
  return <svg width={size} height={size} viewBox="0 0 24 24" aria-hidden="true"
    fill={solid ? 'currentColor' : 'none'} stroke="currentColor" strokeWidth="1.8"
    strokeLinecap="round" strokeLinejoin="round"><path d={paths[name]} /></svg>
}

export function Brand() {
  return <div className="brand">
    <svg width="36" height="38" viewBox="0 0 36 38" aria-hidden="true">
      <path fill="currentColor" d="M18 1C22 3 28 5 33 5.5v11.4c0 8-5.3 14.4-15 20.1C8.3 31.3 3 24.9 3 16.9V5.5C8 5 14 3 18 1Z"/>
      <path d="M9.5 16v3m4.2-7V23M18 9v17m4.3-13v9m4.2-6v3" stroke="var(--logo-line)" strokeWidth="2.4" strokeLinecap="round"/>
    </svg>
    RoomGuard
  </div>
}
