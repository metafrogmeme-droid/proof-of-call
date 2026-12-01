import type { NetworkInfo, NetworkKey } from '@proof-of-call/core';
import { useState, type ReactNode } from 'react';
import { shortAddress } from '../format';
import { NETWORK_LIST } from '../networks';
import { HowItWorks } from '../pages/AboutPage';
import { href } from '../router';
import type { WalletState } from '../wallet';
import { AddressLink, CopyButton, ExternalLink } from './common';

/**
 * Page chrome in the RUNECLAW look shared with KeyLease: network banner, brand bar, hero, three-step strip, help,
 * wallet row and footer. Presentation only: every piece renders state that App already holds.
 */

const SITE = 'https://www.humanoid-traders.com';

const SHORT_NAME: Record<NetworkKey, string> = { mainnet: 'Mainnet', testnet: 'Testnet', local: 'Local' };

/** For example "QIE MAINNET · 1990": always the selected network's own name and chain id. */
export function bannerLabel(network: NetworkInfo): string {
  return `${network.name.toUpperCase()} · ${network.chainId}`;
}

/** Always on screen: which network and which contract the page reads. Mainnet gets its own colour. */
export function NetworkBanner({ network }: { network: NetworkInfo }) {
  const contract = network.proofOfCall;
  return (
    <div
      className={network.key === 'mainnet' ? 'banner banner--bar banner--mainnet' : 'banner banner--bar'}
      role="note"
      aria-label="Network"
    >
      <strong>{bannerLabel(network)}</strong>
      {contract ? (
        <>
          {' · contract '}
          <AddressLink
            network={network}
            address={contract.address}
            label={contract.address}
            copy="Copy contract address"
          />
        </>
      ) : (
        ' · not deployed yet'
      )}
    </div>
  );
}

/** The RUNECLAW wordmark (official media-kit file) and the product name, at the top of every page. */
export function AppBar() {
  return (
    <header className="rc-appbar">
      <a className="rc-brand" href={SITE}>
        <img src="./runeclaw/runeclaw-wordmark.png" width="150" height="28" alt="RUNECLAW" />
      </a>
      <span className="rc-product">Proof of Call</span>
      <nav className="rc-nav" aria-label="Company">
        <ExternalLink url={SITE}>humanoid-traders.com</ExternalLink>
      </nav>
    </header>
  );
}

export function Hero({ network }: { network: NetworkInfo | undefined }) {
  return (
    <div className="hero">
      <h1>Proof of Call</h1>
      <p className="lead">
        Calls are sealed on chain as a hash before their outcome is known, then revealed and scored by the contract
        against the {network?.key === 'mainnet' ? 'QIE Oracle' : 'feed'} prices. Nobody can edit, drop or cherry-pick
        them.
      </p>
    </div>
  );
}

export type StepState = 'done' | 'current' | 'next';

export interface Progress {
  /** A wallet is connected. */
  connected: boolean;
  /** The page shows a call that is sealed on chain. */
  sealed: boolean;
  /** That call is revealed or expired. */
  closed: boolean;
}

const STEPS = [
  { title: 'Connect', text: 'Transactions (reveal, expire) are signed by your own browser wallet.' },
  {
    title: 'Seal a Call',
    text: 'Publishers seal with the open-source command line tool from their own wallet. Nothing is signed on this page.',
  },
  {
    title: 'Verify / Reveal',
    text: 'After the horizon, anyone holding the opening reveals it. The contract checks it against the hash.',
  },
] as const;

/** State of each step: a step is done when the page state says so, and the first open step is the current one. */
export function stepStates(p: Progress): StepState[] {
  const done = [p.connected, p.sealed, p.sealed && p.closed];
  const current = done.indexOf(false);
  return done.map((d, i) => (d ? 'done' : i === current ? 'current' : 'next'));
}

const MARK: Record<StepState, string> = { done: '✓', current: '→', next: '' };

export function Steps({ progress }: { progress: Progress }) {
  const states = stepStates(progress);
  return (
    <section aria-labelledby="start" className="strip">
      <h2 id="start">Start in three steps</h2>
      <ol aria-label="Steps">
        {STEPS.map((s, i) => {
          const state = states[i] ?? 'next';
          return (
            <li key={s.title} className={`step ${state}`} aria-current={state === 'current' ? 'step' : undefined}>
              <span className="num" aria-hidden="true">
                {MARK[state] || String(i + 1)}
              </span>
              <span>
                <strong>{s.title}</strong>
                <span className="sr-only">{state === 'done' ? ' (done)' : ''}</span>
                <br />
                {s.text}
              </span>
            </li>
          );
        })}
      </ol>
    </section>
  );
}

/** Collapsed by default; the How it works route (#/about) opens it. Native details/summary. */
export function HelpPanel({ open }: { open: boolean }) {
  return (
    <details className="rc-help" open={open}>
      <summary>How it works / Help</summary>
      <div className="rc-help-body">
        <HowItWorks />
      </div>
    </details>
  );
}

/** The wallet control and the network switch. */
export function WalletBar({ network, wallet }: { network: NetworkInfo | undefined; wallet: WalletState }) {
  const [choosing, setChoosing] = useState(false);
  const wrongChain = wallet.account && network && wallet.chainId !== network.chainId;
  return (
    <div className="wallet">
      <div className="wallet-row">
        {wallet.account ? (
          <>
            <span className="wallet-account">
              <span className={wrongChain ? 'dot dot-warn' : 'dot'} aria-hidden="true" />
              <code title={wallet.account}>{shortAddress(wallet.account)}</code>
              <CopyButton value={wallet.account} label="Copy wallet address" />
            </span>
            {wrongChain ? (
              <button type="button" onClick={() => void wallet.switchTo(network)}>
                Switch to {network.name}
              </button>
            ) : null}
            <button type="button" onClick={wallet.disconnect}>
              Disconnect
            </button>
          </>
        ) : choosing ? (
          wallet.wallets.length === 0 ? (
            <span className="muted">No browser wallet found</span>
          ) : (
            wallet.wallets.map((w) => (
              <button
                type="button"
                key={w.id}
                onClick={() => {
                  setChoosing(false);
                  void wallet.connect(w);
                }}
              >
                {w.icon ? <img src={w.icon} alt="" width={16} height={16} /> : null} {w.name}
              </button>
            ))
          )
        ) : (
          <button
            type="button"
            className="primary"
            onClick={() => {
              setChoosing(true);
            }}
          >
            Connect wallet
          </button>
        )}
        <nav className="networks" aria-label="Network">
          <div className="net-seg">
            {NETWORK_LIST.map((n) => {
              const active = n.chainId === network?.chainId;
              return (
                <a
                  key={n.key}
                  href={href.network(n.chainId)}
                  className={active ? 'net active' : 'net'}
                  aria-current={active ? 'page' : undefined}
                >
                  {active ? (
                    <>
                      <span className="dot" aria-hidden="true" />
                      {n.name} <span className="net-id">· {n.chainId}</span>
                    </>
                  ) : (
                    SHORT_NAME[n.key]
                  )}
                </a>
              );
            })}
          </div>
        </nav>
      </div>
      {wallet.error ? (
        <p className="error" role="alert">
          {wallet.error}
        </p>
      ) : null}
    </div>
  );
}

/** Company site link and credit at the bottom of every page, with the page's data source. */
export function BrandFooter({ children }: { children?: ReactNode }) {
  return (
    <footer className="rc-footer">
      <div className="footer-row">
        <ExternalLink url={SITE}>humanoid-traders.com</ExternalLink>
        <span className="credit">HUMANOID-TRADERS · RUNECLAW</span>
      </div>
      {children}
    </footer>
  );
}
