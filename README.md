# ruby-build-flags-bench

Ruby をソースから組むとき、ビルドフラグを変えるだけで速くなるのかを測る実験です。

動機は、PHP のベースイメージを公式イメージから自前ビルドに移し、CPU 世代に合わせた最適化などで CPU 時間と Pod 数を減らした事例です（[COLOPL Tech Blog、2026-11-27](https://blog.colopl.dev/entry/2026/11/27/110000)）。PHP の公式イメージは `-O2` で組まれていますが、Ruby は configure の既定が `-O3` です（`configure.ac` の `: ${optflags=-O3}`）。この実験では、Ruby でまだ余地が残っていそうなフラグだけを比べます。

## 比べる変種

| 名前 | 違い | ねらい |
|---|---|---|
| `base` | `./configure --enable-shared --disable-install-doc --enable-yjit`（Ruby の既定の `-O3`） | 基準。公式の `ruby` イメージと同じ、共有ライブラリの `libruby.so` を使う形 |
| `fsi` | `base` + `-fno-semantic-interposition` | `libruby.so` の中から公開 API（`rb_*`）を呼ぶところで、インライン化や直接呼び出しを許す。内部の関数は Ruby がもともと `-fvisibility=hidden` で隠している |
| `bsym` | `fsi` + `DLDFLAGS=-Wl,-Bsymbolic-functions` | `libruby.so` の中の関数どうしの呼び出しを、リンク時に直接つなぐ。`-fno-semantic-interposition` だけでは、ソースファイルをまたぐ呼び出しは PLT を通ったまま。共有ライブラリの形を保ったまま `static` に近づけるかを見る |
| `static` | `--disable-shared` | `libruby.so` を使わず、`ruby` の実行ファイルに組み込む。共有ライブラリのコストの上限を見るための参考 |
| `march` | `base` + `-march=x86-64-v3`（amd64）または `-mcpu=neoverse-n1`（arm64） | CPU の世代に合わせる。x86-64-v3 は AVX2 の世代で、今のクラウドの amd64 はほぼ全部入る。neoverse-n1 は Graviton2 の世代で、Graviton3・4 や Azure Cobalt でも動く。実機でだけ測る |

## 方法

- Debian trixie（`debian:trixie-slim` をダイジェストで固定、apt は snapshot.debian.org の 2026-10-05 に固定）、GCC 14.2、Ruby 3.4.13。
- ベンチマークは [ruby/ruby-bench](https://github.com/ruby/ruby-bench)（commit `43d41e2`）の、Rails に近いもの 6 つ：`railsbench`・`lobsters`・`erubi-rails`・`activerecord`・`liquid-render`・`psych-load`。
- 全変種を 1 つのコンテナに入れ、`--interleave` で交互に走らせる（同じマシンの中で比べるので、マシンごとの性能差は比に入らない）。ruby-bench は ASLR を切り（`setarch -R`）、1 つの CPU に固定して（`taskset`）走らせる。
- インタプリタと YJIT を別々に走らせ、それぞれ `base` を基準に比べる。Rails 7.2 以降は YJIT が既定で有効になる。
- 計測はネットワークを切って行う（gem はイメージを組むときに入れておく）。

### フラグが本当に当たったかの確認

組んだ後に、`RbConfig` の値、`libruby.so`（`static` は `ruby`）の DWARF の `DW_AT_producer`（コンパイル単位ごとに、実際に渡されたフラグが残る）、`libruby.so` の PLT 再配置（`JUMP_SLOT`）の数を `/opt/<名前>/build-info.txt` に書き出し、結果と一緒に残します。設定したつもりのフラグが一部にしか当たっていなかった、という失敗を避けるためです。

## 結果

計測中。

## 読むときの注意

- 組み直すとコードの配置が変わるので、フラグと関係なく数 % 前後に動くことがあります。1〜2 % の差は、フラグの効果とは言い切れません。
- GitHub ホストのランナーは共有の VM なので、ほかの利用者の負荷で揺れます。
- ベンチマークが測るのは Ruby の CPU の部分だけです。実際の Rails アプリは DB や外部 API の待ちが多く、CPU の差がそのままレスポンスタイムに出るわけではありません。効くのは、CPU で台数が決まっている規模の大きい環境です。

## 再現

```sh
git clone https://github.com/ruby/ruby-bench.git ruby-bench
git -C ruby-bench checkout --detach 43d41e22d7fa42e15d07b44e8c78c44960a3feac
docker buildx build --load --target bench --build-arg MARCH_FLAG=-march=x86-64-v3 \
  --build-context ruby-bench=ruby-bench -t rubyflags-bench .
scripts/run-bench.sh rubyflags-bench results/mine
docker run --rm --network none -v "$PWD:/w" rubyflags-bench \
  /opt/base/bin/ruby /w/scripts/summarize.rb /w/results/mine/interp.json /w/results/mine/yjit.json
```

`MARCH_FLAG` を渡さなければ `march` の変種は組みません。GitHub Actions では、`bench` ワークフローを手で起動すると amd64 と arm64 のランナーで同じことをします。
