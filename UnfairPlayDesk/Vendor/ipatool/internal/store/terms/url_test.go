package terms

import "testing"

func TestIsPageURL(t *testing.T) {
	valid := []string{
		"https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage",
		"https://p30-buy.itunes.apple.com:443/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage?cc=us",
	}
	for _, raw := range valid {
		if !IsPageURL(raw) {
			t.Fatalf("expected valid terms URL: %s", raw)
		}
	}

	invalid := []string{
		"",
		"http://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage",
		"https://p-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage",
		"https://p3a-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage",
		"https://user@buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage",
		"https://buy.itunes.apple.com:8443/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage",
		"https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/com.apple.jingle.app.finance.DirectAction/termsPage#frag",
		"https://itunes.apple.com/WebObjects/MZStore.woa/wa/resetAndRedirect?dsf=143462",
	}
	for _, raw := range invalid {
		if IsPageURL(raw) {
			t.Fatalf("expected invalid terms URL: %s", raw)
		}
	}
}
