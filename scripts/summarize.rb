# 使い方: ruby scripts/summarize.rb <ruby-bench の JSON>...
# 各 JSON の最初の実行環境（base）を基準に、変種の速さの比を Markdown の表にする。
# 比は「base の平均時間 / 変種の平均時間」。1.03 なら変種が 3% 速い。
# 括弧の中は Welch の t 検定の p 値（反復ごとの時間で計算。0.05 未満なら太字）。
# 最後の行は、ベンチマークをまたいだ比の幾何平均。
require "json"

def mean(xs) = xs.sum / xs.size

def variance(xs)
  m = mean(xs)
  xs.sum { |x| (x - m)**2 } / (xs.size - 1)
end

# Welch の t 検定の両側 p 値。自由度は Welch–Satterthwaite、分布は t 分布を数値積分で求める
def welch_p(a, b)
  va = variance(a) / a.size
  vb = variance(b) / b.size
  return 1.0 if va + vb == 0
  t = (mean(a) - mean(b)).abs / Math.sqrt(va + vb)
  df = (va + vb)**2 / (va**2 / (a.size - 1) + vb**2 / (b.size - 1))
  2 * t_tail(t, df)
end

# P(T > t)。正則化不完全ベータ関数 I_x(df/2, 1/2) / 2 を連分数で求める
def t_tail(t, df)
  x = df / (df + t * t)
  0.5 * incomplete_beta(x, df / 2.0, 0.5)
end

def incomplete_beta(x, a, b)
  return 0.0 if x <= 0
  return 1.0 if x >= 1
  lbeta = Math.lgamma(a + b)[0] - Math.lgamma(a)[0] - Math.lgamma(b)[0]
  front = Math.exp(Math.log(x) * a + Math.log(1 - x) * b + lbeta)
  if x < (a + 1) / (a + b + 2)
    front * beta_cf(x, a, b) / a
  else
    1 - front * beta_cf(1 - x, b, a) / b
  end
end

def beta_cf(x, a, b)
  tiny = 1e-300
  c = 1.0
  d = 1 - (a + b) * x / (a + 1)
  d = tiny if d.abs < tiny
  d = 1 / d
  h = d
  (1..300).each do |m|
    m2 = 2 * m
    aa = m * (b - m) * x / ((a + m2 - 1) * (a + m2))
    d = 1 + aa * d; d = tiny if d.abs < tiny
    c = 1 + aa / c; c = tiny if c.abs < tiny
    d = 1 / d
    h *= d * c
    aa = -(a + m) * (a + b + m) * x / ((a + m2) * (a + m2 + 1))
    d = 1 + aa * d; d = tiny if d.abs < tiny
    c = 1 + aa / c; c = tiny if c.abs < tiny
    d = 1 / d
    del = d * c
    h *= del
    break if (del - 1).abs < 1e-12
  end
  h
end

ARGV.each do |path|
  raw = JSON.parse(File.read(path))["raw_data"]
  names = raw.keys
  base, *others = names
  benches = raw[base].keys
  puts "### #{File.basename(path, ".json")}（基準: #{base}）"
  puts
  puts "| bench | #{base} (ms) | #{others.join(" | ")} |"
  puts "|---|---:|#{others.map { "---:" }.join("|")}|"
  logs = Hash.new { |h, k| h[k] = [] }
  benches.each do |bench|
    b = raw[base][bench]["bench"]
    cells = others.map do |name|
      v = raw.dig(name, bench, "bench")
      next "—" unless v
      ratio = mean(b) / mean(v)
      logs[name] << Math.log(ratio)
      p = welch_p(b, v)
      text = format("%.3f (p=%.2g)", ratio, p)
      p < 0.05 ? "**#{text}**" : text
    end
    puts "| #{bench} | #{format("%.1f", mean(b) * 1000)} | #{cells.join(" | ")} |"
  end
  geo = others.map { |n| logs[n].empty? ? "—" : format("%.3f", Math.exp(mean(logs[n]))) }
  puts "| 幾何平均 | | #{geo.join(" | ")} |"
  puts
end
