import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { App } from './App';
import './rc/rc-tokens.css';
import './rc/rc-theme.css';
import './rc/rc-base.css';
import './styles.css';

const root = document.getElementById('root');
if (root) {
  createRoot(root).render(
    <StrictMode>
      <App />
    </StrictMode>,
  );
}
