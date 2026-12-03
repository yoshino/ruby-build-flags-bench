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

GitHub ホストのランナー（4 vCPU）で 2 回（run 1・run 2。同じ commit を別々の VM で）測り、参考に手元の M2 Max の Docker（arm64）でも 1 回測りました。amd64 のランナーは回ごとに CPU が違い、run 1 は AMD EPYC 9V74、run 2 は Intel Xeon 6975P-C でした。arm64 は 2 回とも Neoverse-N2 です。

表の数字は、`base` を 1 としたときの速さの比（`base` の平均時間 / 変種の平均時間。大きいほど速い）を、6 つのベンチマークで幾何平均したものです。

| 環境 | モード | `fsi` | `bsym` | `static` | `march` |
|---|---|---:|---:|---:|---:|
| amd64 run 1（AMD EPYC 9V74） | インタプリタ | 1.032 | 1.043 | 1.020 | 0.960 |
| | YJIT | 1.061 | 1.084 | 1.098 | 1.002 |
| amd64 run 2（Intel Xeon 6975P-C） | インタプリタ | 1.052 | 1.081 | 1.066 | 0.991 |
| | YJIT | 1.073 | 1.107 | 1.096 | 0.994 |
| arm64 run 1（Neoverse-N2） | インタプリタ | 1.019 | 1.044 | 1.060 | 0.993 |
| | YJIT | 1.048 | 1.063 | 1.063 | 0.991 |
| arm64 run 2（Neoverse-N2） | インタプリタ | 1.038 | 1.056 | 1.061 | 0.994 |
| | YJIT | 1.047 | 1.080 | 1.082 | 0.998 |
| M2 Max の Docker（参考） | インタプリタ | 0.988 | — | 1.064 | — |
| | YJIT | 1.050 | — | 1.138 | — |

ベンチマークごとの比と p 値は `results/run1-47028258153/<アーキテクチャ>/summary.md` と `results/run2-47036206418/<アーキテクチャ>/summary.md` に、生データ（ruby-bench の JSON）と組んだときの記録（`build-info.txt`）、マシンの情報（`machine.txt`）と一緒にあります。手元の分（`results/local-m2max-docker/`）は、出力先の不具合で JSON が残らず、ログから表だけを戻しました。

GitHub のランナーの 2 回分（2 アーキテクチャ × 2 モード × 6 ベンチマーク = 48 個）を、Welch の t 検定（p < 0.05）で分けると次のとおりです。

| | 有意に速い | 差なし | 有意に遅い |
|---|---:|---:|---:|
| `fsi` | 38 | 9 | 1 |
| `bsym` | 44 | 3 | 1 |
| `static` | 43 | 5 | 0 |
| `march` | 10 | 17 | 21 |

フラグが当たったかの確認は、どの回も通りました。`DW_AT_producer` では、GCC のコンパイル単位 113 個（`static` は 112 個）すべてに、その変種のフラグが残っていました。`libruby.so` の PLT 再配置の数は次のとおりです（`static` は `libruby.so` がない）。

| | `base` | `fsi` | `bsym` | `march` |
|---|---:|---:|---:|---:|
| amd64 | 1414 | 1174 | 272 | 1414 |
| arm64 | 1605 | 1348 | 327 | 1604 |

### 分かったこと

- **`libruby.so` を使うコストは、幾何平均で 2〜10 % ほどある（手元の M2 Max では 6〜14 %）。** `static` は、48 個のうち 43 個で有意に速く、遅いものはなかった。
- **`bsym` で、`libruby.so` を使ったまま、`static` とほぼ同じ速さになる。** 幾何平均で 4〜11 % 速く、`static` との差は ±2 % ほど。PLT 再配置は 5 分の 1 ほどに減った。
- **`fsi` だけでは、`bsym` の 3 分の 2 ほどの効果。** 8 つの幾何平均のすべてで `bsym` に届かない。Ruby は LTO なしで組むので、別のソースファイルにある公開関数（`rb_*`）の呼び出しは、`-fno-semantic-interposition` だけでは直接の呼び出しにならない（PLT 再配置は 2 割足らずしか減らない）。
- **YJIT でも効き、インタプリタより差が大きい回が多い。** YJIT で Ruby のコードが速くなる分、C で書かれた `libruby.so` の中の関数どうしの呼び出しが占める割合が大きくなるためと考えられる（確かめてはいない）。
- **`-march=x86-64-v3` と `-mcpu=neoverse-n1` は効かなかった。** 幾何平均は 0.96〜1.00 で、有意に遅いもの（21 個）が速いもの（10 個）より多い。Ruby の VM は分岐とメモリの読み書きが中心で、新しい命令で速くなる部分が少ないためと考えられる（確かめてはいない）。CPU の世代ごとにイメージを分ける手間には見合わない。

### 取り入れるときに考えること

- `bsym`（`-fno-semantic-interposition` と `-Wl,-Bsymbolic-functions`）
  - `libruby.so` の中から `libruby.so` の関数を呼ぶところは、LD_PRELOAD などで差し替えられなくなる。`libruby.so` の外の関数（glibc の `malloc` など）は対象外なので、jemalloc を LD_PRELOAD で入れる使い方には影響しない。
  - 同じ種類の前例がある。Ubuntu は dpkg-buildflags の既定で LDFLAGS に `-Wl,-Bsymbolic-functions` を入れていて（[noble の既定](https://git.launchpad.net/ubuntu/+source/dpkg/plain/scripts/Dpkg/Vendor/Ubuntu.pm?h=ubuntu/noble)）、Ubuntu の Ruby のパッケージも configure にこの LDFLAGS を渡している。Fedora は libpython を `-fno-semantic-interposition` で組み、5〜27 % 速くなったと報告している（[Fedora Wiki](https://fedoraproject.org/wiki/Changes/PythonNoSemanticInterpositionSpeedup)）。
  - 取り入れる前に、Ruby のテスト（`make check`）が通ることと、使っている gem や道具（プロファイラなど）が `rb_*` の差し替えに頼っていないことを確かめる。
- `static`（`--disable-shared`）
  - `libruby.so` がなくなる。C 拡張の gem は `ruby` の実行ファイルから記号を引くので動く（この実験でも、ベンチマークが使う C 拡張の gem を入れて動かせた）。`libruby.so` にリンクするもの（Ruby を組み込むプログラムなど）は動かない。
  - 公式の `ruby` イメージは `--enable-shared` で組まれている。公式イメージと入れ替えて使う前提なら、`libruby.so` が残る `bsym` のほうが互換を保ちやすい。
- どのフラグも、組み直すとコードの配置が変わって数 % 動く。取り入れるときは、自分のアプリの負荷でも確かめる。

## 読むときの注意

- 組み直すとコードの配置が変わるので、フラグと関係なく数 % 前後に動くことがあります。1〜2 % の差は、フラグの効果とは言い切れません。
- GitHub ホストのランナーは共有の VM なので、ほかの利用者の負荷で揺れます。amd64 の run 1 は揺れが大きく（反復ごとのばらつきの中央値が ±2.7 %、最大 ±8.5 %。ほかの回は中央値 ±0.7〜1.2 %）、`fsi` と `bsym` が有意に遅く出たベンチマーク（liquid-render のインタプリタ）は、どちらもこの回のものです。
- amd64 のランナーは回ごとに CPU が違うので、amd64 の 2 回は、同じマシンの繰り返しではありません。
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
