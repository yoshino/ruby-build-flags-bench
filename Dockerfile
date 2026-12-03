# syntax=docker/dockerfile:1
# Ruby のビルドフラグが性能に効くかを測る実験。
# 基準（base）は、Debian trixie を snapshot に固定し、Ruby を
# `./configure --enable-shared --disable-install-doc --enable-yjit` でソースから組む、よくある自前ビルドの形。
# 変種ごとに prefix と比べたいフラグだけを変えて /opt/<名前> に組み、1 つのコンテナで ruby-bench を交互に走らせる。
ARG DEBIAN_DIGEST=sha256:a29215f6a35e51e22adffa17f89e9d2ef06214e64a2bad10d765c46aea49f11f
ARG SNAPSHOT=20261005T000000Z
ARG RUBY_VERSION=3.4.13
ARG RUBY_SHA256=6474dff9c02ea685fc44877a4807a27366bf109b176dad182108bb8c96d09589

FROM docker.io/library/debian:trixie-slim@${DEBIAN_DIGEST} AS toolchain
ARG SNAPSHOT
RUN echo 'Acquire::Check-Valid-Until "false";' > /etc/apt/apt.conf.d/99snapshot \
 && sed -i -E "s#^URIs: http://deb.debian.org/(debian(-security)?)#URIs: http://snapshot.debian.org/archive/\1/${SNAPSHOT}#" /etc/apt/sources.list.d/debian.sources \
 && apt-get update --error-on=any \
 && apt-get upgrade -y \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl xz-utils gcc make libc6-dev rustc \
      libssl-dev libyaml-dev libffi-dev zlib1g-dev libgmp-dev \
 && apt-get clean
ARG RUBY_VERSION
ARG RUBY_SHA256
RUN mkdir -p /usr/src/ruby && cd /usr/src \
 && curl -fsSL -o ruby.tar.xz "https://cache.ruby-lang.org/pub/ruby/${RUBY_VERSION%.*}/ruby-${RUBY_VERSION}.tar.xz" \
 && echo "${RUBY_SHA256}  ruby.tar.xz" | sha256sum -c - \
 && tar -xJf ruby.tar.xz -C /usr/src/ruby --strip-components=1 && rm ruby.tar.xz
# 使い方: build-ruby <名前> <--enable-shared|--disable-shared> [optflags] [configure に足す引数...]
# optflags が空なら Ruby の既定（GCC では -O3 に -fno-fast-math などが足される）。
# 組んだ後、RbConfig、DWARF の DW_AT_producer、libruby.so の PLT 再配置の数を
# /opt/<名前>/build-info.txt に残す（フラグが本当に当たったかの関門）
COPY <<"EOF" /usr/local/bin/build-ruby
#!/bin/sh
set -eu
name="$1"; shared="$2"; optflags="${3:-}"
shift 2; if [ $# -gt 0 ]; then shift; fi
rm -rf /tmp/ruby && cp -a /usr/src/ruby /tmp/ruby && cd /tmp/ruby
if [ -n "$optflags" ]; then set -- "optflags=$optflags" "$@"; fi
./configure --prefix="/opt/$name" "$shared" --disable-install-doc --enable-yjit "$@" > configure.log 2>&1 || { tail -50 configure.log; exit 1; }
make -j"$(nproc)" > make.log 2>&1 || { tail -80 make.log; exit 1; }
if grep -q 'Following extensions are not compiled' make.log; then grep -A20 'Following extensions' make.log >&2; echo 'Ruby の拡張が欠けている' >&2; exit 1; fi
make install > install.log 2>&1 || { tail -50 install.log; exit 1; }
ruby="/opt/$name/bin/ruby"
lib="$("$ruby" -e 'print RbConfig::CONFIG["ENABLE_SHARED"] == "yes" ? File.join(RbConfig::CONFIG["libdir"], RbConfig::CONFIG["LIBRUBY_SO"]) : RbConfig.ruby')"
{
  echo "name: $name"
  "$ruby" -v
  "$ruby" -e 'puts "yjit available: #{defined?(RubyVM::YJIT) ? true : false}"'
  "$ruby" -e '%w[ENABLE_SHARED optflags CFLAGS XCFLAGS LDFLAGS DLDFLAGS LIBRUBY_DLDFLAGS].each { |k| puts "#{k}: #{RbConfig::CONFIG[k]}" }'
  if [ "$shared" = --enable-shared ]; then echo "PLT relocations (JUMP_SLOT) in $lib: $(readelf -rW "$lib" | grep -c JUMP_SLOT)"; fi
  echo "DW_AT_producer in $lib (compile units, counted):"
  readelf --debug-dump=info --dwarf-depth=1 "$lib" | grep DW_AT_producer | sed -E 's/.*DW_AT_producer *: *(\(indirect string[^)]*\): *)?//' | sort | uniq -c | sort -rn | head -5
} > "/opt/$name/build-info.txt"
cat "/opt/$name/build-info.txt"
rm -rf /tmp/ruby
EOF
RUN chmod +x /usr/local/bin/build-ruby

# 変種。名前は ruby-bench の表の列名にもなる
FROM toolchain AS ruby-base
RUN build-ruby base --enable-shared

FROM toolchain AS ruby-fsi
RUN build-ruby fsi --enable-shared "-O3 -fno-semantic-interposition"

# fsi に、libruby.so の中の関数の呼び出しをリンク時に直接つなぐ -Bsymbolic-functions を足す
# （-fno-semantic-interposition だけでは、ソースファイルをまたぐ呼び出しは PLT を通ったまま）
FROM toolchain AS ruby-bsym
RUN build-ruby bsym --enable-shared "-O3 -fno-semantic-interposition" "DLDFLAGS=-Wl,-Bsymbolic-functions"

FROM toolchain AS ruby-static
RUN build-ruby static --disable-shared

# -march / -mcpu の変種（実機で測るときだけ使う。MARCH_FLAG に -march=x86-64-v3 や -mcpu=neoverse-n1 を渡す）
FROM toolchain AS ruby-march
ARG MARCH_FLAG=""
RUN if [ -n "$MARCH_FLAG" ]; then build-ruby march --enable-shared "-O3 $MARCH_FLAG"; else mkdir -p /opt/march; fi

FROM toolchain AS bench
RUN apt-get install -y --no-install-recommends build-essential git pkg-config libsqlite3-dev procps util-linux \
 && apt-get clean
COPY --from=ruby-base /opt/base /opt/base
COPY --from=ruby-fsi /opt/fsi /opt/fsi
COPY --from=ruby-bsym /opt/bsym /opt/bsym
COPY --from=ruby-static /opt/static /opt/static
COPY --from=ruby-march /opt/march /opt/march
COPY --from=ruby-bench . /bench
WORKDIR /bench
ARG BENCHES="railsbench lobsters erubi-rails activerecord liquid-render psych-load"
# gem を変種ごとに入れておく（計測は --network none で走らせる）。1 回ずつ走らせると use_gemfile が bundle install する
RUN set -eu; \
    for v in base fsi bsym static march; do \
      [ -x /opt/$v/bin/ruby ] || continue; \
      /opt/base/bin/ruby run_benchmarks.rb --once --no-sudo --turbo --no-pinning --skip-yjit --skip-zjit \
        -e "$v::/opt/$v/bin/ruby" --out_path /tmp/warm $BENCHES; \
    done; \
    rm -rf /tmp/warm
