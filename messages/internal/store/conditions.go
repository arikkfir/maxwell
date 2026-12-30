package store

import (
	"strings"
	"unicode/utf8"
)

// conditions are what every row of a query meets, with the values of their places.
type conditions struct {
	terms     []string
	arguments []any
}

func (c *conditions) add(term string, arguments ...any) {
	c.terms, c.arguments = append(c.terms, term), append(c.arguments, arguments...)
}

// addWanted adds a condition on a fact, unless either will do.
func (c *conditions) addWanted(factTerm string, isWanted *bool) {
	if isWanted != nil {
		c.add("("+factTerm+") = ?", *isWanted)
	}
}

// addAny adds a condition that a row meets by meeting any one of the terms, unless there are none.
func (c *conditions) addAny(terms conditions) {
	if len(terms.terms) > 0 {
		c.add("("+strings.Join(terms.terms, " OR ")+")", terms.arguments...)
	}
}

// addIn adds the condition that an expression is one of the values, unless there are none.
func addIn[T any](c *conditions, expression string, values []T) {
	if len(values) == 0 {
		return
	}
	c.add(expression + " IN (?" + strings.Repeat(", ?", len(values)-1) + ")")
	for _, value := range values {
		c.arguments = append(c.arguments, value)
	}
}

// addWords adds the conditions that a message holds every one of the words, anywhere in it.
func (c *conditions) addWords(words []string) {
	var phrases []string
	for _, word := range words {
		if utf8.RuneCountInString(word) >= minIndexedRuneCount {
			phrases = append(phrases, `"`+strings.ReplaceAll(word, `"`, `""`)+`"`)
			continue
		}
		pattern := containsPattern(word)
		c.add(`(message.text LIKE ? ESCAPE '\' OR message.subject LIKE ? ESCAPE '\')`, pattern, pattern)
	}
	if len(phrases) > 0 {
		c.add("message.row_number IN (SELECT rowid FROM message_text WHERE message_text MATCH ?)", strings.Join(phrases, " "))
	}
}

// where is all of it, as a WHERE clause takes it.
func (c *conditions) where() string {
	if len(c.terms) == 0 {
		return "TRUE"
	}
	return strings.Join(c.terms, " AND ")
}
