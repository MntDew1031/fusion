export function FusionWordmark() {
  return (
    <svg className="fusion-wordmark" viewBox="0 2 64 22" width="64" height="22" role="img" aria-label="Fusion">
      <g fill="none" stroke="var(--text)" strokeWidth="2.1" strokeLinecap="round" strokeLinejoin="round">
        <path d="M5.5 20 V9 Q5.5 5 10 5 M2.5 10.5 H9.5" />
        <path d="M13.5 10 V16 Q13.5 20 17.75 20 Q22 20 22 16 V10 M22 16 V20" />
        <path d="M33 11.4 Q31.5 10 29.6 10 Q26.3 10 26.3 12.5 Q26.3 14.5 29.6 15 Q33 15.5 33 17.5 Q33 20 29.5 20 Q27.4 20 26 18.7" />
        <path d="M37 10 V20" />
        <path d="M53.5 20 V10 M53.5 14 Q53.5 10 57.5 10 Q61.5 10 61.5 14 V20" />
      </g>
      <circle cx="37" cy="6.25" r="1.05" fill="var(--text)" />
      <g transform="translate(45.3 15) scale(0.175)">
        <g fill="none" stroke="var(--wordmark-swirl)" strokeWidth="12" strokeLinecap="round">
          <path d="M8 -6 C20 -14 32 0 26 16" /><path transform="rotate(120)" d="M8 -6 C20 -14 32 0 26 16" /><path transform="rotate(240)" d="M8 -6 C20 -14 32 0 26 16" />
        </g>
        <circle r="7" fill="var(--wordmark-swirl)" />
      </g>
    </svg>
  );
}
