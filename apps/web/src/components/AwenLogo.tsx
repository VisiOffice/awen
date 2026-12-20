interface AwenLogoProps {
  size?: number;
  animated?: boolean;
  className?: string;
}

const AWEN_TRANSFORM = "translate(0 512) scale(0.045714 -0.045714)";

const AWEN_BODY_PATH =
  "M4900 10409 c-1172 -112 -2192 -589 -3011 -1408 -1134 -1135 -1623 -2717 -1330 -4304 360 -1946 1963 -3520 3922 -3851 366 -62 968 -85 1274 -48 607 73 1092 215 1521 443 l115 61 442 492 c243 270 555 617 692 771 138 153 340 378 450 500 488 539 1095 1213 1119 1242 l26 31 -3 2689 c-3 3050 8 2716 -93 2918 -116 234 -295 385 -534 452 -99 28 -1052 27 -1150 0 -303 -86 -517 -302 -605 -612 -23 -81 -21 -79 -68 -47 -466 318 -1206 579 -1867 658 -158 19 -749 28 -900 13z m664 -2404 c1366 -160 2331 -1417 2126 -2770 -189 -1245 -1338 -2154 -2585 -2046 -1800 156 -2809 2132 -1873 3666 490 801 1415 1257 2332 1150z";

const AWEN_TAIL_PATH =
  "M9955 3579 c-204 -221 -864 -956 -1285 -1428 -179 -201 -357 -401 -397 -445 -40 -45 -73 -84 -73 -88 -1 -40 453 -343 701 -468 510 -257 1178 -424 1417 -355 352 102 516 510 328 816 -18 30 -55 90 -83 134 -166 266 -296 598 -372 945 -49 225 -63 372 -70 744 l-6 320 -160 -175z";

export function AwenLogo({ size = 34, animated = false, className = "" }: AwenLogoProps) {
  return (
    <svg
      xmlns="http://www.w3.org/2000/svg"
      viewBox="0 0 512 512"
      width={size}
      height={size}
      role="img"
      aria-label="Awen"
      className={`awen-logo ${animated ? "awen-logo--animated" : ""} ${className}`.trim()}
    >
      <g className="awen-logo-body">
        <g transform={AWEN_TRANSFORM} fill="currentColor" stroke="none">
          <path d={AWEN_BODY_PATH} />
        </g>
      </g>
      <g className="awen-logo-tail">
        <g transform={AWEN_TRANSFORM} fill="#F96838" stroke="none">
          <path d={AWEN_TAIL_PATH} />
        </g>
      </g>
    </svg>
  );
}
