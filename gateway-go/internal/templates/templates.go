package templates

import "strings"

type Template struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Language    string `json:"language"`
	Filename    string `json:"filename"`
	Description string `json:"description"`
	Code        string `json:"code"`
	ContextJSON string `json:"context_json,omitempty"`
}

var builtinTemplates = []Template{
	{
		ID:          "dsl-vip-discount",
		Name:        "VIP Discount & Tax Rule",
		Language:    "dsl",
		Filename:    "vip_discount.rule.rkt",
		Description: "Menghitung diskon bertingkat berdasarkan tier pelanggan, lalu menambahkan pajak PPN.",
		Code: `; Business Rule: VIP Discount & Tax Calculation
(let* ([subtotal (sum order.items)]
       [rate (cond
               [(and customer.active (== customer.tier "VIP") (>= subtotal 1000000)) 20]
               [(and customer.active (== customer.tier "GOLD")) 10]
               [(>= subtotal 500000) 5]
               [else 0])]
       [after_disc (discount subtotal rate)]
       [tax_amt (tax after_disc tax_rate)]
       [grand_total (round-to (+ after_disc tax_amt) 2)])
  (obj
    "customer" customer.name
    "tier" customer.tier
    "subtotal" subtotal
    "discount_percent" rate
    "after_discount" after_disc
    "tax" (round-to tax_amt 2)
    "grand_total" grand_total))`,
		ContextJSON: `{
  "customer": {
    "name": "Budi Santoso",
    "tier": "VIP",
    "active": true
  },
  "order": {
    "items": [350000, 450000, 500000]
  },
  "tax_rate": 11
}`,
	},
	{
		ID:          "dsl-loan-eligibility",
		Name:        "Loan Eligibility Rule",
		Language:    "dsl",
		Filename:    "loan_check.rule.rkt",
		Description: "Evaluasi kelayakan kredit berdasarkan skor, rasio cicilan terhadap pendapatan, dan usia.",
		Code: `; Business Rule: Credit / Loan Eligibility
(let* ([dti (round-to (pct-of monthly_debt monthly_income) 2)]
       [approved (and (>= credit_score 680)
                      (<= dti 40)
                      (between? age 21 60))]
       [max_loan (if approved
                     (* monthly_income 12)
                     0)])
  (obj
    "approved" approved
    "credit_score" credit_score
    "debt_to_income_pct" dti
    "max_loan" max_loan
    "decision" (if approved "APPROVED" "REJECTED")))`,
		ContextJSON: `{
  "credit_score": 735,
  "monthly_income": 15000000,
  "monthly_debt": 4200000,
  "age": 31
}`,
	},
	{
		ID:          "dsl-cart-analytics",
		Name:        "Cart Metrics & Aggregation",
		Language:    "dsl",
		Filename:    "cart_metrics.rule.rkt",
		Description: "Agregasi sum, avg, min, max, dan pct pada daftar harga keranjang belanja.",
		Code: `; Financial Aggregation Demo
(obj
  "count" (count prices)
  "sum" (sum prices)
  "avg" (round-to (avg prices) 2)
  "min" (min prices)
  "max" (max prices)
  "service_fee_2_5_pct" (round-to (pct (sum prices) 2.5) 2))`,
		ContextJSON: `{
  "prices": [125000, 89000, 240000, 150000, 95000]
}`,
	},
	{
		ID:          "python-hello-stats",
		Name:        "Python Fibonacci & Stats",
		Language:    "python",
		Filename:    "main.py",
		Description: "Menghasilkan deret Fibonacci dan ringkasan statistik dalam format JSON.",
		Code: `import json

def fibonacci(n):
    seq = [0, 1]
    for _ in range(2, n):
        seq.append(seq[-1] + seq[-2])
    return seq[:n]

nums = fibonacci(12)
summary = {
    "sequence": nums,
    "sum": sum(nums),
    "avg": round(sum(nums) / len(nums), 2),
    "max": max(nums),
}
print(json.dumps(summary, indent=2))
`,
	},
	{
		ID:          "js-pipeline",
		Name:        "JavaScript Order Pipeline",
		Language:    "javascript",
		Filename:    "main.js",
		Description: "Transformasi array transaksi menggunakan filter, map, dan reduce.",
		Code: `const orders = [
  { id: "ORD-1", total: 150000, paid: true },
  { id: "ORD-2", total: 420000, paid: false },
  { id: "ORD-3", total: 310000, paid: true },
  { id: "ORD-4", total: 275000, paid: true },
];

const paidOrders = orders.filter((o) => o.paid);
const revenue = paidOrders.reduce((acc, o) => acc + o.total, 0);

console.log(JSON.stringify({
  paidCount: paidOrders.length,
  revenue,
  averageOrder: Math.round(revenue / paidOrders.length),
}, null, 2));
`,
	},
	{
		ID:          "bash-diagnostics",
		Name:        "Bash Sandbox Info",
		Language:    "bash",
		Filename:    "main.sh",
		Description: "Menampilkan informasi dasar environment sandbox yang terisolasi.",
		Code: `#!/usr/bin/env bash
set -euo pipefail

echo "=== Sandbox Environment ==="
echo "User   : $(whoami 2>/dev/null || id -un)"
echo "PWD    : $(pwd)"
echo "Kernel : $(uname -sr)"
echo "Items  :"
for i in 1 2 3; do
  echo "  - step $i completed"
done
`,
	},
	{
		ID:          "go-concurrent-sum",
		Name:        "Go Concurrent Sum",
		Language:    "go",
		Filename:    "main.go",
		Description: "Menghitung jumlah slice menggunakan dua goroutine dan channel.",
		Code: `package main

import "fmt"

func sumPart(nums []int, ch chan<- int) {
	total := 0
	for _, n := range nums {
		total += n
	}
	ch <- total
}

func main() {
	data := []int{10, 20, 30, 40, 50, 60}
	mid := len(data) / 2
	ch := make(chan int, 2)

	go sumPart(data[:mid], ch)
	go sumPart(data[mid:], ch)

	a, b := <-ch, <-ch
	fmt.Printf("Part A = %d, Part B = %d, Total = %d\n", a, b, a+b)
}
`,
	},
}

func List(languageFilter string) []Template {
	lang := strings.ToLower(strings.TrimSpace(languageFilter))
	if lang == "" {
		out := make([]Template, len(builtinTemplates))
		copy(out, builtinTemplates)
		return out
	}
	if lang == "racket" {
		lang = "dsl"
	} else if lang == "js" {
		lang = "javascript"
	} else if lang == "sh" {
		lang = "bash"
	} else if lang == "py" {
		lang = "python"
	}

	var out []Template
	for _, t := range builtinTemplates {
		if t.Language == lang {
			out = append(out, t)
		}
	}
	return out
}
