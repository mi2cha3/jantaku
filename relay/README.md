# どこでも雀卓の中継サーバー

ネット経由で対戦するときに、親機と参加者の間でメッセージを受け渡します。Cloudflare Workers の無料プランで動きます。

[![Cloudflareに置く](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/mi2cha3/jantaku/tree/main/relay)

置いたあとに出る `https://jantaku-relay.….workers.dev` のURLを、`index.html` の `RELAY` に設定します。
