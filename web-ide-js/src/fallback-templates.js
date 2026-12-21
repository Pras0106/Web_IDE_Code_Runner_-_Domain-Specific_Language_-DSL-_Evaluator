export const FALLBACK_TEMPLATES = [
  {
    id: "dsl-vip-discount",
    name: "VIP Discount & Tax Rule",
    language: "dsl",
    filename: "vip_discount.rule.rkt",
    description: "Menghitung diskon bertingkat berdasarkan tier pelanggan dan PPN.",
    code: `; Business Rule: VIP Discount & Tax Calculation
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
    context_json: `{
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
    id: "python-hello-stats",
    name: "Python Fibonacci & Stats",
    language: "python",
    filename: "main.py",
    description: "Deret Fibonacci dan ringkasan statistik JSON.",
    code: `import json

def fibonacci(n):
    seq = [0, 1]
    for _ in range(2, n):
        seq.append(seq[-1] + seq[-2])
    return seq[:n]

nums = fibonacci(12)
print(json.dumps({"sequence": nums, "sum": sum(nums), "max": max(nums)}, indent=2))
`,
  },
  {
    id: "js-pipeline",
    name: "JavaScript Order Pipeline",
    language: "javascript",
    filename: "main.js",
    description: "Filter dan agregasi array transaksi.",
    code: `const orders = [
  { id: "ORD-1", total: 150000, paid: true },
  { id: "ORD-2", total: 420000, paid: false },
  { id: "ORD-3", total: 310000, paid: true },
];
const paid = orders.filter((o) => o.paid);
console.log(JSON.stringify({ paidCount: paid.length, revenue: paid.reduce((a, b) => a + b.total, 0) }, null, 2));
`,
  },
  {
    id: "bash-diagnostics",
    name: "Bash Sandbox Info",
    language: "bash",
    filename: "main.sh",
    description: "Informasi dasar environment sandbox.",
    code: `#!/usr/bin/env bash
echo "User   : $(id -un)"
echo "PWD    : $(pwd)"
echo "Kernel : $(uname -sr)"
`,
  },
  {
    id: "go-concurrent-sum",
    name: "Go Concurrent Sum",
    language: "go",
    filename: "main.go",
    description: "Penjumlahan paralel dengan goroutine dan channel.",
    code: `package main

import "fmt"

func sum(nums []int, ch chan<- int) {
	t := 0
	for _, n := range nums {
		t += n
	}
	ch <- t
}

func main() {
	data := []int{10, 20, 30, 40, 50, 60}
	ch := make(chan int, 2)
	go sum(data[:3], ch)
	go sum(data[3:], ch)
	fmt.Println("Total:", <-ch+<-ch)
}
`,
  },
];
