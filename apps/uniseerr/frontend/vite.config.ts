import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import tailwindcss from '@tailwindcss/vite';
import react from '@vitejs/plugin-react';
import { defineConfig, type Plugin } from 'vite';

const SWAGGER_UI_ASSETS = ['swagger-ui.css', 'swagger-ui-bundle.js'] as const;

function copySelfHostedSwaggerUi(outDir: string): Plugin {
  return {
    name: 'copy-self-hosted-swagger-ui',
    closeBundle() {
      const require = createRequire(import.meta.url);
      const sourceDir = path.dirname(require.resolve('swagger-ui-dist/package.json'));
      const targetDir = path.join(outDir, 'swagger-ui');
      fs.mkdirSync(targetDir, { recursive: true });
      for (const fileName of SWAGGER_UI_ASSETS) {
        fs.copyFileSync(path.join(sourceDir, fileName), path.join(targetDir, fileName));
      }
    },
  };
}

const OUT_DIR = path.resolve(__dirname, 'dist');

export default defineConfig({
  plugins: [react(), tailwindcss(), copySelfHostedSwaggerUi(OUT_DIR)],
  build: {
    outDir: OUT_DIR,
    emptyOutDir: true,
    sourcemap: false,
  },
  server: {
    port: 5173,
    proxy: {
      '/api': 'http://127.0.0.1:8080',
      '/api-docs': 'http://127.0.0.1:8080',
      '/swagger-ui': 'http://127.0.0.1:8080',
      '/healthz': 'http://127.0.0.1:8080',
    },
  },
});
