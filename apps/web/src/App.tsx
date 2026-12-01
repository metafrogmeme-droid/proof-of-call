import { useEffect } from 'react';
import { callKey } from '@proof-of-call/core';
import { AppBar, BrandFooter, HelpPanel, Hero, NetworkBanner, Steps, WalletBar } from './components/Chrome';
import { Card, PublicNotice } from './components/common';
import { useNetworkData } from './data';
import { defaultNetwork, networkByChainId } from './networks';
import { CallPage } from './pages/CallPage';
import { NetworkPage } from './pages/NetworkPage';
import { PublisherPage } from './pages/PublisherPage';
import { href, useRoute, type Route } from './router';
import { useWallet } from './wallet';

function chainIdOf(route: Route): number | undefined {
  if (route.page === 'network' || route.page === 'publisher') return route.chainId;
  if (route.page === 'call') return route.route.chainId;
  return undefined;
}

export function App() {
  const route = useRoute();
  const wallet = useWallet();
  const chainId = chainIdOf(route);
  const network = chainId === undefined ? defaultNetwork() : networkByChainId(chainId);
  const data = useNetworkData(network, wallet);

  useEffect(() => {
    if (route.page === 'home') {
      const n = defaultNetwork();
      if (n) window.location.replace(href.network(n.chainId));
    }
  }, [route]);

  // The call in view, if any, drives the three-step strip.
  const call =
    route.page === 'call' ? data.index?.calls.get(callKey(route.route.publisher, route.route.callId)) : undefined;
  const progress = {
    connected: wallet.account !== null,
    sealed: call !== undefined,
    closed: !!call && (!!call.revealed || !!call.expired),
  };

  let body;
  if (route.page === 'about')
    body = null; // the help panel, open on this route, is the page
  else if (chainId !== undefined && !network)
    body = <Card title="Unknown network">This app knows no deployment for chain id {chainId}.</Card>;
  else if (!network) body = <Card title="No network configured">This build contains no deployment records.</Card>;
  else if (route.page === 'publisher')
    body = <PublisherPage network={network} data={data} publisher={route.publisher} />;
  else if (route.page === 'call') body = <CallPage network={network} data={data} route={route.route} wallet={wallet} />;
  else if (route.page === 'not-found')
    body = (
      <Card title="Page not found">
        Nothing here. Go to the <a href={href.network(network.chainId)}>overview</a>.
      </Card>
    );
  else body = <NetworkPage network={network} data={data} />;

  return (
    <>
      {network ? <NetworkBanner network={network} /> : null}
      <main>
        <AppBar />
        <Hero network={network} />
        <Steps progress={progress} />
        <HelpPanel open={route.page === 'about'} />
        <WalletBar network={network} wallet={wallet} />
        {body}
        <PublicNotice />
        <BrandFooter>
          <p className="footer-meta">
            {data.source === 'wallet'
              ? 'Data read through your wallet’s connection.'
              : data.source === 'rpc' && network
                ? `Data read from the ${network.name} RPC.`
                : ''}{' '}
            {data.head !== null ? `Latest block ${data.head.toString()}.` : ''}{' '}
            {network?.proofOfCall ? (
              <button type="button" className="link" onClick={data.refresh}>
                Refresh
              </button>
            ) : null}
          </p>
        </BrandFooter>
      </main>
    </>
  );
}
