package onetimecode

import (
	"slices"
	"strings"
	"testing"
)

func TestHide(t *testing.T) {
	tests := map[string]struct{ text, want string }{
		"English":                 {"Your verification code is 123456. Don't share it.", "Your verification code is [code hidden]. Don't share it."},
		"code first":              {"482913 is your Facebook code", "[code hidden] is your Facebook code"},
		"Hebrew":                  {"קוד האימות שלך הוא 5821", "קוד האימות שלך הוא [code hidden]"},
		"Hebrew, on its own line": {"סיסמה חד-פעמית לכניסה לבנק:\n774201", "סיסמה חד-פעמית לכניסה לבנק:\n[code hidden]"},
		"Hebrew prefix":           {"הקוד לכניסה הוא: 774201", "הקוד לכניסה הוא: [code hidden]"},
		"split by a dash":         {"Your WhatsApp code: 123-456", "Your WhatsApp code: [code hidden]"},
		"split by a space":        {"Use 123 456 to log in", "Use [code hidden] to log in"},
		"Google's":                {"G-482913 is your Google verification code.", "[code hidden] is your Google verification code."},
		"letters and digits":      {"Passcode: X7K9P2", "Passcode: [code hidden]"},
		"in a link":               {"Verify: https://bank.example/v?c=482913", "Verify: https://bank.example/v?c=[code hidden]"},
		"in a link's path":        {"Sign in: https://bank.example/v/774201", "Sign in: https://bank.example/v/[code hidden]"},
		"right after a colon":     {"Your code:774201.", "Your code:[code hidden]."},
		"two codes":               {"Code 1111, then PIN 2222", "Code [code hidden], then PIN [code hidden]"},
		"a payment": {
			`קוד לאישור עסקה בסך 1250 ש"ח ב-12/12/2026 הוא 987654`, `קוד לאישור עסקה בסך 1250 ש"ח ב-12/12/2026 הוא [code hidden]`,
		},
		"an amount":                {"Use code at checkout for $1000 off, 15.50 EUR shipping", "Use code at checkout for $1000 off, 15.50 EUR shipping"},
		"a phone number":           {"The code didn't come? Call 03-1234567, +972541234567 or *2700", "The code didn't come? Call 03-1234567, +972541234567 or *2700"},
		"a spaced phone number":    {"Password help: 054 123 4567", "Password help: 054 123 4567"},
		"beside another number":    {"Code 123456 10 minutes left. Step 2 654321", "Code [code hidden] 10 minutes left. Step 2 [code hidden]"},
		"an American number":       {"Reset your password at 555-123-4567", "Reset your password at 555-123-4567"},
		"a word with a digit":      {"The code for your iPhone15 is on its way", "The code for your iPhone15 is on its way"},
		"no word of a code":        {"Meet me at 1830, flat 1204", "Meet me at 1830, flat 1204"},
		"a number far from a word": {"code " + string(make([]byte, 300)) + " 123456", "code " + string(make([]byte, 300)) + " 123456"},
		"nothing":                  {"", ""},
	}
	for name, test := range tests {
		if got := Hide(test.text)[0]; got != test.want {
			t.Errorf("%s: got %q, want %q", name, got, test.want)
		}
	}
}

func TestHideInTextsOfOneMessage(t *testing.T) {
	farAway := strings.Repeat("a long address ", 30)
	for name, test := range map[string]struct{ texts, want []string }{
		"the word before":    {[]string{"Click to verify", "https://bank.example/v/774201"}, []string{"Click to verify", "https://bank.example/v/[code hidden]"}},
		"the word after":     {[]string{"774201", "", "Your code"}, []string{"[code hidden]", "", "Your code"}},
		"far from the word":  {[]string{"Your code", farAway + "774201"}, []string{"Your code", farAway + "[code hidden]"}},
		"a word in none":     {[]string{"See you at", "flat 1204"}, []string{"See you at", "flat 1204"}},
		"a currency between": {[]string{"Your PIN, not $", "7742"}, []string{"Your PIN, not $", "[code hidden]"}},
		"among letters":      {[]string{"Code: 774201", "https://bank.example/v774201x"}, []string{"Code: [code hidden]", "https://bank.example/v[code hidden]x"}},
		"no texts":           {nil, []string{}},
	} {
		if got := Hide(test.texts...); !slices.Equal(got, test.want) {
			t.Errorf("%s: got %q, want %q", name, got, test.want)
		}
	}
}
