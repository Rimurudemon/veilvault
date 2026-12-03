import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// base "./" so the built site works from any path (e.g. GitHub Pages). The bundle is ~600 kB because the
// ABIs and viem are included; that's fine for a single-page app.
export default defineConfig({ plugins: [react()], base: "./", build: { chunkSizeWarningLimit: 800 } });
