import type { Config } from 'tailwindcss';

export default {
  content: ['./index.html', './src/**/*.{ts,tsx}'],
  theme: {
    extend: {
      colors: {
        ink: {
          950: '#060a14',
          900: '#0a1020',
          850: '#0e1629',
          800: '#121c33',
          700: '#1a2742',
          600: '#243455',
          500: '#33476d',
        },
        steel: {
          300: '#a9c6e8',
          400: '#7fa8d6',
          500: '#5b8cc4',
          600: '#4372a8',
          700: '#345a86',
        },
        muted: '#8b9bb8',
      },
      fontFamily: {
        sans: ['Inter', 'system-ui', '-apple-system', 'Segoe UI', 'Roboto', 'sans-serif'],
        mono: ['"JetBrains Mono"', 'ui-monospace', 'SFMono-Regular', 'monospace'],
      },
      keyframes: {
        rise: { '0%': { opacity: '0', transform: 'translateY(6px)' }, '100%': { opacity: '1', transform: 'none' } },
      },
      animation: { rise: 'rise 220ms ease-out both' },
    },
  },
  plugins: [],
} satisfies Config;
