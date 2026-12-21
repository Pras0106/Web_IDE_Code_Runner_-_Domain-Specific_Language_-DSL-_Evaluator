/** @type {import('tailwindcss').Config} */
export default {
  content: ["./index.html", "./src/**/*.{js,ts}"],
  theme: {
    extend: {
      colors: {
        ide: {
          bg: "#1e1e1e",
          sidebar: "#252526",
          panel: "#18181b",
          header: "#2d2d2d",
          border: "#3c3c3c",
          accent: "#007acc",
        },
      },
    },
  },
  plugins: [],
};
