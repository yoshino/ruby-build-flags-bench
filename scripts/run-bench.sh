#!/bin/sh
# 使い方: scripts/run-bench.sh <イメージ> <結果のディレクトリ>
# イメージに入っている変種（/opt/<名前>）を、ruby-bench で交互に走らせる。
# インタプリタと YJIT を別々に走らせ、それぞれ base を基準に比べる（interp.* と yjit.*）。
# --out-name はディレクトリの指定（--out_path）を無視するので、出力先をパスごと渡す。
# 計測はネットワークを切って行う（gem はイメージを組むときに入れてある）。
set -eu
image="$1"
mkdir -p "$2"
out="$(cd "$2" && pwd)"
benches="${BENCHES:-railsbench lobsters erubi-rails activerecord liquid-render psych-load}"

run() { docker run --rm --network none "$@"; }

variants="$(run "$image" sh -c 'for v in base fsi bsym static march; do if [ -x /opt/$v/bin/ruby ]; then echo $v; fi; done')"
echo "variants: $(echo $variants)"
run "$image" sh -c 'for v in base fsi bsym static march; do if [ -f /opt/$v/build-info.txt ]; then cat /opt/$v/build-info.txt; echo; fi; done' > "$out/build-info.txt"
run "$image" sh -c 'lscpu; echo; echo "nproc: $(nproc)"; free -m' > "$out/machine.txt"

for mode in interp yjit; do
  set --
  for v in $variants; do
    if [ "$mode" = yjit ]; then
      set -- "$@" -e "$v::/opt/$v/bin/ruby --yjit"
    else
      set -- "$@" -e "$v::/opt/$v/bin/ruby"
    fi
  done
  # shellcheck disable=SC2086 # benches は空白区切りの一覧
  run -v "$out:/out" "$image" /opt/base/bin/ruby run_benchmarks.rb \
    --no-sudo --turbo --interleave --pvalue "$@" --out-name "/out/$mode" $benches
done
