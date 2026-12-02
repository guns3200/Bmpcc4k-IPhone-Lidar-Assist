import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import './index.css';
import { validateContent } from './data';

if (import.meta.env.DEV) {
  const problems = validateContent();
  if (problems.length) console.warn('[content] Problems found in src/data:\n' + problems.join('\n'));
}

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
