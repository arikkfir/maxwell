// Package onetimecode finds the one-time codes in texts, by their shape and the words around them, so that agents don't
// get to see them. The agent gate hides them in what it answers, and the store keeps its searches from finding them.
package onetimecode

import (
	"regexp"
	"slices"
	"strings"
	"unicode"
)

// Placeholder takes a code's place.
const Placeholder = "[code hidden]"

// maxKeywordDistance is how far, in bytes, a code may be from the word that gives it away. It takes in a whole SMS.
const maxKeywordDistance = 200

// A hidden number that was no code costs an agent little, and a code that is shown is a second factor given away. So the
// words are many, and what they mean elsewhere doesn't matter.
var keywords = regexp.MustCompile(`(?i)\bcodes?\b|\botp\b|\bpin\b|pass\s?codes?|passwords?|verif(?:y|ication)|authenticat|one[- ]time|\b2fa\b|` +
	`\blog[- ]?in\b|\bsign[- ]?in\b|security number|קוד|סיסמ|אימות|הזדהות|חד[- ־]פעמי|כניסה ל`)

// candidates are the numbers and the mixes of letters and digits in a text, whole, so that isCode can tell them apart.
var candidates = regexp.MustCompile(
	`\d{3} \d{3}\b|\d{4} \d{4}\b|\d{2} \d{2} \d{2}\b|` + // A code that its sender split.
		`[A-Za-z]{1,3}-\d{4,8}\b|` + // Google's G-123456.
		`\d+(?:[-./:,]\d+)+|` + // A date, a time or an amount, or a code with a dash.
		`[0-9A-Za-z]+`)

var (
	amountPrefix = regexp.MustCompile(`(?:[$€£₪]|\bILS|\bNIS|\bUSD|\bEUR)\s?$`)
	amountSuffix = regexp.MustCompile(`^\s?(?:[$€£₪%]|ש["״']?ח|שקל|(?:ILS|NIS|USD|EUR)\b)`)
	// The second is of the numbers that are dialled with a star, as a bank's are in Israel.
	phoneNumbers = regexp.MustCompile(`[+(]?\d[\d\-() ]*\d|\*\d{3,5}\b`)
	// What a phone number starts with, beside +, or is split like.
	phoneNumberShape = regexp.MustCompile(`^[+(*0]|^(?:1-)?\d{3}-\d{3}-\d{4}$`)
)

// Hide answers the texts of one message, such as its subject and its words, with a placeholder for each one-time code.
// The word that gives a code away may be in another of the texts.
func Hide(texts ...string) []string {
	shown := slices.Clone(texts)
	if !slices.ContainsFunc(texts, hasDigit) {
		return shown
	}
	keywordSpans := make([][][]int, len(texts))
	keywordTextCount := 0
	for index, text := range texts {
		if keywordSpans[index] = keywords.FindAllStringIndex(text, -1); len(keywordSpans[index]) > 0 {
			keywordTextCount++
		}
	}
	var codes []string
	for index, text := range texts {
		isKeywordInAnother := keywordTextCount > 1 || keywordTextCount == 1 && len(keywordSpans[index]) == 0
		if hasDigit(text) && (isKeywordInAnother || len(keywordSpans[index]) > 0) {
			var textCodes []string
			shown[index], textCodes = hideIn(text, keywordSpans[index], isKeywordInAnother)
			codes = append(codes, textCodes...)
		}
	}
	// A link may hold the same code among letters, where it doesn't look like one.
	for index := range shown {
		for _, code := range codes {
			shown[index] = strings.ReplaceAll(shown[index], code, Placeholder)
		}
	}
	return shown
}

func hasDigit(text string) bool { return strings.ContainsAny(text, "0123456789") }

// hideIn answers one text without its codes, and the codes.
func hideIn(text string, keywordSpans [][]int, isKeywordInAnother bool) (shownText string, codes []string) {
	phoneNumberSpans := findPhoneNumbers(text)
	var shown strings.Builder
	shownEnd := 0
	for _, span := range candidates.FindAllStringIndex(text, -1) {
		start, end := span[0], span[1]
		isNearKeyword := isKeywordInAnother || slices.ContainsFunc(keywordSpans, func(keyword []int) bool {
			return start-keyword[1] <= maxKeywordDistance && keyword[0]-end <= maxKeywordDistance
		})
		isInPhoneNumber := slices.ContainsFunc(phoneNumberSpans, func(phoneNumber []int) bool {
			return phoneNumber[0] <= start && end <= phoneNumber[1]
		})
		if !isNearKeyword || isInPhoneNumber || !isCode(text[:start], text[start:end], text[end:]) {
			continue
		}
		shown.WriteString(text[shownEnd:start])
		shown.WriteString(Placeholder)
		codes = append(codes, text[start:end])
		shownEnd = end
	}
	shown.WriteString(text[shownEnd:])
	return shown.String(), codes
}

// isCode tells whether a candidate has a code's shape, and what is around it doesn't make it something else.
func isCode(before, candidate, after string) bool {
	digitCount, upperCount, lowerCount := 0, 0, 0
	for _, r := range candidate {
		switch {
		case unicode.IsDigit(r):
			digitCount++
		case unicode.IsUpper(r):
			upperCount++
		case unicode.IsLower(r):
			lowerCount++
		}
	}
	letterCount := upperCount + lowerCount
	if letterCount == 0 {
		if digitCount < 4 || digitCount > 8 || strings.ContainsAny(candidate, "./:,") {
			return false
		}
		return !amountPrefix.MatchString(before) && !amountSuffix.MatchString(after)
	}
	if strings.Contains(candidate, "-") {
		return digitCount >= 4
	}
	// Words with a digit in them, such as iPhone15, have mostly small letters.
	return digitCount > 0 && lowerCount == 0 && letterCount+digitCount >= 5 && letterCount+digitCount <= 10
}

// findPhoneNumbers answers where the text's phone numbers are. A code beside another number is not one.
func findPhoneNumbers(text string) [][]int {
	return slices.DeleteFunc(phoneNumbers.FindAllStringIndex(text, -1), func(span []int) bool {
		number := text[span[0]:span[1]]
		digitCount := 0
		for _, r := range number {
			if unicode.IsDigit(r) {
				digitCount++
			}
		}
		isLongEnough := digitCount >= 9 || number[0] == '*'
		return !isLongEnough || digitCount > 15 || !phoneNumberShape.MatchString(number)
	})
}
