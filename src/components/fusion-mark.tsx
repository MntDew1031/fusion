export function FusionMark({ size = 28 }: { size?: number }) {
  return (
    <span className="fusion-glyph" style={{ width: size, height: size }} aria-hidden="true">
      <svg viewBox="0 0 1024 1024" focusable="false">
        <g transform="translate(512 512) scale(7.5)">
          <g fill="none" stroke="var(--wordmark-swirl)" strokeWidth="7" strokeLinecap="round">
            <path d="M8 -6 C20 -14 32 0 26 16" />
            <path transform="rotate(120)" d="M8 -6 C20 -14 32 0 26 16" />
            <path transform="rotate(240)" d="M8 -6 C20 -14 32 0 26 16" />
          </g>
          <circle r="6" fill="var(--wordmark-swirl)" />
        </g>
      </svg>
    </span>
  );
}
