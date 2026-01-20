#!/usr/bin/env bash
set -e
# Creates scraper/ tree, public files, and CI workflow.
# Usage:
#   1) Place this script in the root of your local repo clone of https://github.com/pnperl/Bharat-Monitor
#   2) Run: chmod +x setup_scraper_files.sh
#   3) Run: ./setup_scraper_files.sh

HERE="$(pwd)"
echo "Creating scraper files in: $HERE"

mkdir -p scraper/scrapers
mkdir -p scraper/tests/fixtures
mkdir -p public
mkdir -p public/data
mkdir -p .github/workflows

# config.yaml
cat > scraper/config.yaml <<'YAML'
output_path: "public/data/deals.json"
rate_limit_seconds: 1.0
user_agent: "default"
target_domains:
  - amazon.in
  - www.amazon.in
  - flipkart.com
  - www.flipkart.com

selectors:
  amazon.in:
    title:
      - "#productTitle"
      - "#title"
      - "h1.a-size-large"
    price:
      - "#priceblock_ourprice"
      - "#priceblock_dealprice"
      - ".a-price .a-offscreen"
    image:
      - "#landingImage"
      - "#imgTagWrapperId img"
      - "img#main-image"
    rating:
      - "span#acrPopover"
      - "span[data-hook='rating-out-of-text']"
      - "i.a-icon-star span"
    review_count:
      - "#acrCustomerReviewText"
      - "#reviews-medley-footer span"
      - "#averageCustomerReviews"
  flipkart.com:
    title:
      - "span.B_NuCI"
      - "div._35KyD6 h1"
    price:
      - "div._30jeq3._16Jk6d"
      - "div._30jeq3"
    image:
      - "img._396cs4"
      - "div._3k-BhJ img"
    rating:
      - "div._3LWZlK"
      - "span._2d4LTz"
    review_count:
      - "span._2_R_DZ"
      - "span._2J4LW6"

fallbacks:
  default_image: "https://via.placeholder.com/300?text=No+Image"
  default_rating: 0
  default_review_count: 0
YAML

# .env.example
cat > scraper/.env.example <<'ENV'
OPENAI_API_KEY=
GEMINI_API_KEY=
USER_AGENT=Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36
REQUEST_TIMEOUT=10
RATE_LIMIT_SECONDS=1.0
ENV

# requirements.txt
cat > scraper/requirements.txt <<'REQ'
requests>=2.28
beautifulsoup4>=4.11
python-dotenv>=1.0
pytest>=7.0
urllib3>=1.26
lxml>=4.9
PyYAML>=6.0
REQ

# scrapers package init
cat > scraper/scrapers/__init__.py <<'PY'
from .base import BaseScraper
from .amazon import AmazonScraper
from .flipkart import FlipkartScraper
PY

# base scraper
cat > scraper/scrapers/base.py <<'PY'
import time
import logging
import requests
from bs4 import BeautifulSoup
from urllib.parse import urlparse
from typing import Optional
from ..scrapers.utils import respect_robots, sanitize_text, load_env

logger = logging.getLogger("scraper.base")
logger.setLevel(logging.INFO)


class BaseScraper:
    def __init__(self, url: str, config: dict, session: Optional[requests.Session] = None):
        self.url = url
        self.config = config
        self.session = session or requests.Session()
        self.env = load_env()
        self.headers = {
            "User-Agent": self.env.get("USER_AGENT") or config.get("user_agent") or "Mozilla/5.0"
        }

    def fetch(self) -> Optional[str]:
        parsed = urlparse(self.url)
        if not respect_robots(self.url, self.headers["User-Agent"]):
            logger.warning("Blocked by robots.txt: %s", self.url)
            return None
        rate_seconds = float(self.config.get("rate_limit_seconds", 1.0))
        time.sleep(rate_seconds)
        try:
            resp = self.session.get(self.url, headers=self.headers, timeout=int(self.env.get("REQUEST_TIMEOUT", 10)))
            resp.raise_for_status()
            return resp.text
        except Exception as e:
            logger.exception("Error fetching %s: %s", self.url, e)
            return None

    def parse(self, html: str) -> BeautifulSoup:
        return BeautifulSoup(html, "lxml")

    def extract(self) -> dict:
        raise NotImplementedError("extract must be implemented by child classes")

    def choose_first_text(self, soup, selectors):
        for sel in selectors or []:
            el = soup.select_one(sel)
            if el:
                return sanitize_text(el.get_text() if el.name != "img" else el.get("src") or "")
        return None

    def choose_first_attr(self, soup, selectors, attr="src"):
        for sel in selectors or []:
            el = soup.select_one(sel)
            if el:
                val = el.get(attr)
                if val:
                    return val
        return None
PY

# amazon scraper
cat > scraper/scrapers/amazon.py <<'PY'
from .base import BaseScraper
from ..exporters import compute_ai_fields
from ..scrapers.utils import normalize_price
from urllib.parse import urlparse
import uuid
import datetime
import re


class AmazonScraper(BaseScraper):
    def extract(self) -> dict:
        html = self.fetch()
        if not html:
            return {}
        soup = self.parse(html)
        selectors = self.config.get("selectors", {}).get("amazon.in", {})

        title = self.choose_first_text(soup, selectors.get("title"))
        price_text = self.choose_first_text(soup, selectors.get("price"))
        if not price_text:
            meta_price = soup.select_one("meta[property='og:price:amount'], meta[name='price']")
            price_text = meta_price.get("content") if meta_price else None

        image = self.choose_first_attr(soup, selectors.get("image"), attr="src")
        if not image:
            og = soup.select_one("meta[property='og:image']")
            image = og["content"] if og and og.get("content") else None

        rating_text = self.choose_first_text(soup, selectors.get("rating"))
        review_count_text = self.choose_first_text(soup, selectors.get("review_count"))

        price_current = normalize_price(price_text)
        price_mrp = None
        discount_percent = None

        try:
            rating = float(rating_text.strip().split()[0]) if rating_text else None
        except Exception:
            rating = None

        try:
            review_count = int(''.join(ch for ch in (review_count_text or "") if ch.isdigit())) if review_count_text else None
        except Exception:
            review_count = None

        path = urlparse(self.url).path
        m = re.search(r"/([A-Z0-9]{10})(?:[/?]|$)", path)
        asin = m.group(1) if m else None
        product_id = asin or str(uuid.uuid5(uuid.NAMESPACE_URL, self.url))

        now = datetime.datetime.utcnow().isoformat() + "Z"

        return {
            "id": product_id,
            "title": title or "",
            "platform": "amazon",
            "category": None,
            "image_url": image,
            "product_url": self.url,
            "price_current": price_current,
            "price_mrp": price_mrp,
            "discount_percent": discount_percent,
            "price_history": [],
            "rating": rating,
            "review_count": review_count,
            "ai_decision": None,
            "ai_score": None,
            "ai_reason": None,
            "last_updated": now
        }
PY

# flipkart scraper
cat > scraper/scrapers/flipkart.py <<'PY'
from .base import BaseScraper
from ..scrapers.utils import normalize_price
from urllib.parse import urlparse
import uuid
import datetime


class FlipkartScraper(BaseScraper):
    def extract(self) -> dict:
        html = self.fetch()
        if not html:
            return {}
        soup = self.parse(html)
        selectors = self.config.get("selectors", {}).get("flipkart.com", {})

        title = self.choose_first_text(soup, selectors.get("title"))
        price_text = self.choose_first_text(soup, selectors.get("price"))
        image = self.choose_first_attr(soup, selectors.get("image"), attr="src")
        rating_text = self.choose_first_text(soup, selectors.get("rating"))
        review_count_text = self.choose_first_text(soup, selectors.get("review_count"))

        price_current = normalize_price(price_text)
        price_mrp = None
        discount_percent = None

        try:
            rating = float(rating_text.strip().split()[0]) if rating_text else None
        except Exception:
            rating = None

        try:
            review_count = int(''.join(ch for ch in (review_count_text or "") if ch.isdigit())) if review_count_text else None
        except Exception:
            review_count = None

        path = urlparse(self.url).path
        product_id = str(uuid.uuid5(uuid.NAMESPACE_URL, self.url))

        now = datetime.datetime.utcnow().isoformat() + "Z"

        return {
            "id": product_id,
            "title": title or "",
            "platform": "flipkart",
            "category": None,
            "image_url": image,
            "product_url": self.url,
            "price_current": price_current,
            "price_mrp": price_mrp,
            "discount_percent": discount_percent,
            "price_history": [],
            "rating": rating,
            "review_count": review_count,
            "ai_decision": None,
            "ai_score": None,
            "ai_reason": None,
            "last_updated": now
        }
PY

# utils
cat > scraper/scrapers/utils.py <<'PY'
import os
import re
from urllib.parse import urlparse, urljoin
import urllib.robotparser
import logging
from dotenv import dotenv_values

logger = logging.getLogger("scraper.utils")
logger.setLevel(logging.INFO)


def load_env():
    values = {}
    values.update(os.environ)
    values.update(dotenv_values(".env"))
    return values


def respect_robots(url: str, user_agent: str = "Mozilla/5.0") -> bool:
    parsed = urlparse(url)
    robots_url = urljoin(f"{parsed.scheme}://{parsed.netloc}", "/robots.txt")
    rp = urllib.robotparser.RobotFileParser()
    try:
        rp.set_url(robots_url)
        rp.read()
        return rp.can_fetch(user_agent, url)
    except Exception as e:
        logger.warning("Could not read robots.txt (%s): %s", robots_url, e)
        return True


def normalize_price(text: str):
    if not text:
        return None
    t = re.sub(r"[^\d\.]", "", text.replace(",", ""))
    try:
        if t == "":
            return None
        return float(t)
    except Exception:
        return None


def sanitize_text(text: str):
    if not text:
        return text
    return " ".join(text.strip().split())


def fallback_value(value, default):
    return value if value is not None else default
PY

# exporters
cat > scraper/exporters.py <<'PY'
import json
import os
from typing import List, Dict
import datetime


def load_existing(path: str) -> Dict[str, dict]:
    if not os.path.exists(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            arr = json.load(f)
            return {p["id"]: p for p in arr}
    except Exception:
        return {}


def merge_and_write(products: List[Dict], out_path: str):
    existing = load_existing(out_path)
    now = datetime.datetime.utcnow().isoformat() + "Z"

    final = {}
    for p in products:
        pid = p.get("id")
        if not pid:
            continue
        prev = existing.get(pid, {})

        prev_history = prev.get("price_history", [])
        current_price = p.get("price_current")
        if current_price is not None:
            new_history = prev_history + [current_price] if prev_history else [current_price]
        else:
            new_history = prev_history

        new_history = new_history[-90:]

        merged = {
            **prev,
            **p,
            "price_history": new_history,
            "last_updated": p.get("last_updated", now)
        }

        if merged.get("ai_decision") is None:
            merged = compute_ai_fields(merged)

        final[pid] = merged

    arr = list(final.values())
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(arr, f, ensure_ascii=False, indent=2)
    return arr


def compute_ai_fields(product: Dict) -> Dict:
    rating = product.get("rating") or 0
    discount = product.get("discount_percent") or 0
    history = product.get("price_history") or []
    price = product.get("price_current")
    low_90 = min(history) if history else None

    score = 0
    score += max(0, min(1, rating / 5.0)) * 60
    score += max(0, min(1, discount / 100.0)) * 40
    ai_score = round(score)

    reason_parts = []
    decision = "WAIT"
    if price is None:
        decision = "AVOID"
        reason_parts.append("missing price")
    else:
        if (low_90 is not None) and (price < low_90 * 0.95):
            decision = "BUY"
            reason_parts.append("price below 90-day low")
        elif discount >= 30:
            decision = "BUY"
            reason_parts.append(f"{discount}% discount")
        elif rating >= 4.3 and discount >= 10:
            decision = "BUY"
            reason_parts.append("high rating + discount")
        elif rating < 3.0:
            decision = "AVOID"
            reason_parts.append("low rating")
        else:
            decision = "WAIT"
            reason_parts.append("no strong signal")

    product["ai_decision"] = decision
    product["ai_score"] = ai_score
    product["ai_reason"] = "; ".join(reason_parts)
    return product
PY

# run_scrape CLI
cat > scraper/run_scrape.py <<'PY'
#!/usr/bin/env python3
import argparse
import yaml
import os
from urllib.parse import urlparse
from scrapers.amazon import AmazonScraper
from scrapers.flipkart import FlipkartScraper
from exporters import merge_and_write
from scrapers.utils import load_env

SCRAPER_MAP = {
    "amazon.in": AmazonScraper,
    "www.amazon.in": AmazonScraper,
    "flipkart.com": FlipkartScraper,
    "www.flipkart.com": FlipkartScraper
}


def load_config():
    here = os.path.dirname(__file__)
    cfg_path = os.path.join(here, "config.yaml")
    with open(cfg_path, "r", encoding="utf-8") as f:
        return yaml.safe_load(f)


def choose_scraper(url: str, config: dict):
    netloc = urlparse(url).netloc.lower()
    for domain, cls in SCRAPER_MAP.items():
        if domain in netloc:
            return cls(url, config)
    return None


def run(urls):
    config = load_config()
    env = load_env()
    products = []
    for url in urls:
        scraper = choose_scraper(url, config)
        if not scraper:
            print(f"No scraper for URL: {url} (skipping)")
            continue
        print("Scraping:", url)
        data = scraper.extract()
        if data:
            fallbacks = config.get("fallbacks", {})
            if not data.get("image_url"):
                data["image_url"] = fallbacks.get("default_image")
            if data.get("rating") is None:
                data["rating"] = fallbacks.get("default_rating", 0)
            if data.get("review_count") is None:
                data["review_count"] = fallbacks.get("default_review_count", 0)
            products.append(data)
        else:
            print("No data extracted for", url)

    out_path = config.get("output_path", "public/data/deals.json")
    written = merge_and_write(products, out_path)
    print(f"Wrote {len(written)} products to {out_path}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", help="Single URL to scrape")
    parser.add_argument("--urls", help="Path to file with URLs (one per line)")
    args = parser.parse_args()

    urls = []
    if args.url:
        urls.append(args.url)
    if args.urls:
        with open(args.urls, "r", encoding="utf-8") as f:
            for line in f:
                u = line.strip()
                if u:
                    urls.append(u)
    if not urls:
        parser.print_help()
        return

    run(urls)


if __name__ == "__main__":
    main()
PY
chmod +x scraper/run_scrape.py

# tests
cat > scraper/tests/test_amazon.py <<'PY'
import os
from scrapers.amazon import AmazonScraper

HERE = os.path.dirname(__file__)

def load_config():
    cfg_path = os.path.join(os.path.dirname(HERE), "config.yaml")
    import yaml as _yaml
    with open(cfg_path, "r", encoding="utf-8") as f:
        return _yaml.safe_load(f)

def test_amazon_extraction_from_fixture():
    cfg = load_config()
    fixture = os.path.join(HERE, "fixtures", "amazon_product.html")
    url = "https://www.amazon.in/dp/B08EXAMPLE"

    class DummySession:
        def get(self, *args, **kwargs):
            class R:
                status_code = 200
                def raise_for_status(self): pass
                text = open(fixture, "r", encoding="utf-8").read()
            return R()

    s = AmazonScraper(url, cfg, session=DummySession())
    data = s.extract()

    assert data["platform"] == "amazon"
    assert data["id"] is not None
    assert "Example Product" in data["title"]
    assert data["image_url"].startswith("https")
    assert isinstance(data["price_current"], (float, type(None)))
PY

cat > scraper/tests/test_flipkart.py <<'PY'
import os
from scrapers.flipkart import FlipkartScraper

HERE = os.path.dirname(__file__)

def load_config():
    cfg_path = os.path.join(os.path.dirname(HERE), "config.yaml")
    import yaml as _yaml
    with open(cfg_path, "r", encoding="utf-8") as f:
        return _yaml.safe_load(f)

def test_flipkart_extraction_from_fixture():
    cfg = load_config()
    fixture = os.path.join(HERE, "fixtures", "flipkart_product.html")
    url = "https://www.flipkart.com/item/example-product"

    class DummySession:
        def get(self, *args, **kwargs):
            class R:
                status_code = 200
                def raise_for_status(self): pass
                text = open(fixture, "r", encoding="utf-8").read()
            return R()

    s = FlipkartScraper(url, cfg, session=DummySession())
    data = s.extract()

    assert data["platform"] == "flipkart"
    assert data["id"] is not None
    assert "Example Flipkart" in data["title"]
    assert data["image_url"] is not None
PY

# fixtures
cat > scraper/tests/fixtures/amazon_product.html <<'HTML'
<!doctype html>
<html>
<head>
  <meta property="og:image" content="https://images.amazon.in/images/I/EXAMPLE.jpg" />
  <meta property="og:price:amount" content="1299.00" />
  <title>Example Product - Amazon</title>
</head>
<body>
  <span id="productTitle">Example Product from Amazon</span>
  <span id="priceblock_ourprice">₹1,299.00</span>
  <span id="acrPopover" title="4.5 out of 5 stars">4.5 out of 5 stars</span>
  <span id="acrCustomerReviewText">1,234 ratings</span>
  <img id="landingImage" src="https://images.amazon.in/images/I/EXAMPLE.jpg" />
</body>
</html>
HTML

cat > scraper/tests/fixtures/flipkart_product.html <<'HTML'
<!doctype html>
<html>
<head>
  <title>Example Flipkart Product</title>
</head>
<body>
  <span class="B_NuCI">Example Flipkart Product</span>
  <div class="_30jeq3 _16Jk6d">₹2,499</div>
  <img class="_396cs4" src="https://rukminim1.flixcart.com/image/EXAMPLE.jpg" />
  <div class="_3LWZlK">4.2</div>
  <span class="_2_R_DZ">456 Ratings &amp; 34 Reviews</span>
</body>
</html>
HTML

# public/app.js
cat > public/app.js <<'JS'
// Frontend loader: fetches /public/data/deals.json and renders product grid.
(async function loadDeals() {
  try {
    const res = await fetch('/public/data/deals.json', { cache: 'no-cache' });
    if (!res.ok) {
      console.warn('Could not load deals.json:', res.status);
      return;
    }
    const products = await res.json();
    if (!Array.isArray(products)) {
      console.warn('deals.json is not an array');
      return;
    }

    const grid = document.querySelector('#product-grid') || document.querySelector('.product-grid');
    if (!grid) {
      console.warn('Product grid container not found');
      return;
    }

    grid.innerHTML = '';

    for (const p of products) {
      try {
        if (!p || !p.id || !p.title) continue;
        const item = document.createElement('div');
        item.className = 'product-card';
        item.innerHTML = `
          <a class="product-link" href="${escapeHtml(p.product_url)}" target="_blank" rel="noopener">
            <div class="product-image">
              <img src="${escapeHtml(p.image_url || '/images/placeholder.png')}" alt="${escapeHtml(p.title)}" loading="lazy">
            </div>
            <div class="product-body">
              <h3 class="product-title">${escapeHtml(p.title)}</h3>
              <div class="product-meta">
                <span class="product-price">₹${formatPrice(p.price_current)}</span>
                ${p.price_mrp ? `<span class="product-mrp">₹${formatPrice(p.price_mrp)}</span>` : ''}
                ${typeof p.discount_percent === 'number' ? `<span class="product-discount">${p.discount_percent}% off</span>` : ''}
              </div>
              <div class="product-rating">
                <span class="rating">${p.rating ? p.rating.toFixed(1) : '—'}</span>
                <span class="reviews">(${p.review_count || 0})</span>
              </div>
              <div class="ai-decision ${p.ai_decision ? p.ai_decision.toLowerCase() : ''}">
                <strong>${p.ai_decision || ''}</strong>
                <small>${p.ai_reason || ''}</small>
              </div>
            </div>
          </a>
        `;
        grid.appendChild(item);
      } catch (e) {
        console.error('Error rendering product', p && p.id, e);
        continue;
      }
    }

    function formatPrice(v) {
      if (typeof v === 'number') return v.toLocaleString('en-IN', { maximumFractionDigits: 0 });
      return '--';
    }

    function escapeHtml(str) {
      if (!str) return '';
      return String(str)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
    }
  } catch (e) {
    console.error('Could not load deals:', e);
  }
})();
JS

# sample deals.json
cat > public/data/deals.json <<'JSON'
[
  {
    "id": "B08EXAMPLE",
    "title": "Example Product from Amazon",
    "platform": "amazon",
    "category": null,
    "image_url": "https://images.amazon.in/images/I/EXAMPLE.jpg",
    "product_url": "https://www.amazon.in/dp/B08EXAMPLE",
    "price_current": 1299.0,
    "price_mrp": null,
    "discount_percent": null,
    "price_history": [
      1499.0,
      1399.0,
      1299.0
    ],
    "rating": 4.5,
    "review_count": 1234,
    "ai_decision": "BUY",
    "ai_score": 86,
    "ai_reason": "30% discount",
    "last_updated": "2026-01-18T00:00:00Z"
  },
  {
    "id": "flipkart-example-1",
    "title": "Example Flipkart Product",
    "platform": "flipkart",
    "category": null,
    "image_url": "https://rukminim1.flixcart.com/image/EXAMPLE.jpg",
    "product_url": "https://www.flipkart.com/item/example-product",
    "price_current": 2499.0,
    "price_mrp": null,
    "discount_percent": null,
    "price_history": [
      2799.0,
      2599.0,
      2499.0
    ],
    "rating": 4.2,
    "review_count": 456,
    "ai_decision": "WAIT",
    "ai_score": 74,
    "ai_reason": "no strong signal",
    "last_updated": "2026-01-18T00:00:00Z"
  }
]
JSON

# GitHub Actions workflow
cat > .github/workflows/scraper-ci.yml <<'YAML'
# Scraper CI: tests on push/PR, scheduled/manual scraper run, uploads deals.json as artifact
name: Scraper CI

on:
  push:
    branches:
      - main
  pull_request:
    branches:
      - main
  workflow_dispatch:
    inputs:
      run_scraper:
        description: 'Run scraper after tests (true/false)'
        required: false
        default: 'false'
      urls:
        description: 'Comma-separated URLs to scrape (optional). If blank, workflow will use urls.txt if present.'
        required: false
        default: ''
  schedule:
    - cron: '0 2 * * *' # daily at 02:00 UTC

jobs:
  tests:
    name: Run tests
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v4
        with:
          python-version: '3.10'
      - uses: actions/cache@v4
        with:
          path: ~/.cache/pip
          key: ${{ runner.os }}-pip-${{ hashFiles('**/scraper/requirements.txt') }}
          restore-keys: |
            ${{ runner.os }}-pip-
      - name: Install deps
        run: |
          python -m pip install --upgrade pip
          pip install -r scraper/requirements.txt PyYAML
      - name: Run pytest
        run: |
          pytest -q scraper/tests

  scrape:
    name: Run scraper (scheduled/manual)
    runs-on: ubuntu-latest
    needs: tests
    if: >
      github.event_name == 'schedule' ||
      github.event_name == 'workflow_dispatch'
    env:
      OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}
      GEMINI_API_KEY: ${{ secrets.GEMINI_API_KEY }}
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v4
        with:
          python-version: '3.10'
      - uses: actions/cache@v4
        with:
          path: ~/.cache/pip
          key: ${{ runner.os }}-pip-${{ hashFiles('**/scraper/requirements.txt') }}
          restore-keys: |
            ${{ runner.os }}-pip-
      - name: Install deps
        run: |
          python -m pip install --upgrade pip
          pip install -r scraper/requirements.txt PyYAML
      - name: Prepare .env from secrets
        run: |
          printf "" > scraper/.env
          if [ -n "${{ secrets.OPENAI_API_KEY }}" ]; then
            printf "OPENAI_API_KEY=${{ secrets.OPENAI_API_KEY }}\n" >> scraper/.env
          fi
          if [ -n "${{ secrets.GEMINI_API_KEY }}" ]; then
            printf "GEMINI_API_KEY=${{ secrets.GEMINI_API_KEY }}\n" >> scraper/.env
          fi
          printf "USER_AGENT=github-actions-bot\nREQUEST_TIMEOUT=15\n" >> scraper/.env
      - name: Decide whether to run scraper
        id: decide
        run: |
          RUN=false
          if [ "${{ github.event_name }}" = "schedule" ]; then
            RUN=true
          fi
          if [ "${{ github.event_name }}" = "workflow_dispatch" ]; then
            if [ "${{ github.event.inputs.run_scraper }}" = "true" ]; then
              RUN=true
            fi
          fi
          echo "run=${RUN}" >> $GITHUB_OUTPUT
      - name: Run scraper (if enabled)
        if: steps.decide.outputs.run == 'true'
        run: |
          INPUT_URLS="${{ github.event.inputs.urls || '' }}"
          if [ -n "$INPUT_URLS" ]; then
            echo "$INPUT_URLS" | tr ',' '\n' > /tmp/urls.txt
            python scraper/run_scrape.py --urls /tmp/urls.txt
          elif [ -f urls.txt ]; then
            python scraper/run_scrape.py --urls urls.txt
          else
            echo "No URLs provided — skipping."
            exit 0
          fi
      - name: Check for deals.json
        id: check_deals
        run: |
          if [ -f public/data/deals.json ]; then
            echo "exists=true" >> $GITHUB_OUTPUT
          else
            echo "exists=false" >> $GITHUB_OUTPUT
          fi
      - name: Upload deals.json artifact
        if: steps.check_deals.outputs.exists == 'true'
        uses: actions/upload-artifact@v4
        with:
          name: deals-json
          path: public/data/deals.json
YAML

echo "All files created."
echo "Next steps (run from repo root):"
echo "  chmod +x setup_scraper_files.sh"
echo "  ./setup_scraper_files.sh"
echo ""
echo "Then create branch, commit and push:"
echo "  git fetch origin || true"
echo "  git checkout -b scraper-integration"
echo "  git add ."
echo "  git commit -m \"feat(scraper): add scraper integration, tests, and CI workflow\" || echo 'Nothing to commit'"
echo "  git push -u origin scraper-integration"