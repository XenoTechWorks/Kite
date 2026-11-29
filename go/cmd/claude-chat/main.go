// claude-chat: talk with Claude in the terminal, through the Claude API (the official Anthropic
// Go SDK). Replies stream in as they're written; the conversation carries on until /reset or you
// leave (Ctrl+D or /quit). Ctrl+C stops a reply.
//
//	claude-chat                   a conversation
//	claude-chat "a question"      one answer, then exit
//	claude-chat -model claude-sonnet-5-5 -effort low
//
// The API key comes from $ANTHROPIC_API_KEY, or the file ~/.config/anthropic/api-key.
package main

import (
	"bufio"
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"

	"github.com/anthropics/anthropic-sdk-go/v2"
	"github.com/anthropics/anthropic-sdk-go/v2/option"
)

const system = "You are Claude, chatting with the user in a text terminal on KernelProject2, a hobby " +
	"operating system. Your replies are shown as plain text: write short paragraphs and simple " +
	"lists, and don't use Markdown tables or headings."

const (
	dim   = "\x1b[2m"
	bold  = "\x1b[1m"
	blue  = "\x1b[34m"
	reset = "\x1b[0m"
)

// Models that take the server-side refusal fallback ("default" picks the fallback model by the
// kind of refusal), so a declined request is answered by another model instead of just stopping.
var fallbackModels = map[string]bool{
	"claude-opus-5-5": true, "claude-opus-5": true, "claude-sonnet-5-5": true,
	"claude-fable-5-2": true, "claude-fable-5-1": true,
}

type chat struct {
	client   anthropic.Client
	model    string
	effort   string
	messages []anthropic.BetaMessageParam
}

func main() {
	model := flag.String("model", "claude-opus-5-5", "the Claude model")
	effort := flag.String("effort", "medium", "how hard it thinks: low, medium, high, xhigh or max")
	flag.Parse()

	var opts []option.RequestOption
	if os.Getenv("ANTHROPIC_API_KEY") == "" {
		data, err := os.ReadFile(keyPath())
		if err != nil {
			fmt.Fprintf(os.Stderr, "claude-chat: no API key. Put it in %s, or set ANTHROPIC_API_KEY.\n"+
				"(Make one at https://platform.claude.com, under API keys.)\n", keyPath())
			os.Exit(1)
		}
		opts = append(opts, option.WithAPIKey(strings.TrimSpace(string(data))))
	}
	c := &chat{client: anthropic.NewClient(opts...), model: *model, effort: *effort}

	if flag.NArg() > 0 {
		if !c.ask(strings.Join(flag.Args(), " ")) {
			os.Exit(1)
		}
		return
	}

	fmt.Printf("%sClaude (%s). Type a message; /help for commands, Ctrl+D to leave.%s\n", dim, c.model, reset)
	in := bufio.NewScanner(os.Stdin)
	in.Buffer(make([]byte, 64*1024), 1024*1024)
	for {
		fmt.Printf("\n%s%syou›%s ", bold, blue, reset)
		if !in.Scan() {
			fmt.Println()
			return
		}
		line := strings.TrimSpace(in.Text())
		switch {
		case line == "":
			continue
		case line == "/quit" || line == "/exit":
			return
		case line == "/help":
			fmt.Println(dim + "/reset          start a new conversation\n" +
				"/model NAME     use another model (now " + c.model + ")\n" +
				"/effort LEVEL   low, medium, high, xhigh or max (now " + c.effort + ")\n" +
				"/quit           leave (or Ctrl+D)" + reset)
		case line == "/reset":
			c.messages = nil
			fmt.Println(dim + "(a new conversation)" + reset)
		case strings.HasPrefix(line, "/model "):
			c.model = strings.TrimSpace(strings.TrimPrefix(line, "/model "))
			fmt.Println(dim + "(model: " + c.model + ")" + reset)
		case strings.HasPrefix(line, "/effort "):
			c.effort = strings.TrimSpace(strings.TrimPrefix(line, "/effort "))
			fmt.Println(dim + "(effort: " + c.effort + ")" + reset)
		default:
			c.ask(line)
		}
	}
}

func keyPath() string {
	home := os.Getenv("HOME")
	if home == "" {
		home = "/root"
	}
	return filepath.Join(home, ".config", "anthropic", "api-key")
}

// ask sends one message and streams the reply. False if it failed.
func (c *chat) ask(text string) bool {
	c.messages = append(c.messages, anthropic.NewBetaUserMessage(anthropic.NewBetaTextBlock(text)))
	params := anthropic.BetaMessageNewParams{
		Model:        c.model,
		MaxTokens:    64000,
		System:       []anthropic.BetaTextBlockParam{{Text: system}},
		Messages:     c.messages,
		OutputConfig: anthropic.BetaOutputConfigParam{Effort: anthropic.BetaOutputConfigEffort(c.effort)},
	}
	if fallbackModels[c.model] {
		params.Betas = []anthropic.AnthropicBeta{anthropic.AnthropicBetaServerSideFallback2026_07_01}
		params.Fallbacks = anthropic.BetaFallbacksParamOfDefault()
	}

	// Ctrl+C stops this reply, not the program.
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	stream := c.client.Beta.Messages.NewStreaming(ctx, params)
	fmt.Printf("%sclaude›%s ", bold, reset)
	thinking := false
	wrote := false
	msg := anthropic.BetaMessage{}
	for stream.Next() {
		event := stream.Current()
		if err := msg.Accumulate(event); err != nil {
			break
		}
		switch e := event.AsAny().(type) {
		case anthropic.BetaRawContentBlockStartEvent:
			// Thinking comes first, without its text: show that something's happening.
			if e.ContentBlock.Type == "thinking" && !wrote && !thinking {
				fmt.Print(dim + "thinking…" + reset)
				thinking = true
			}
		case anthropic.BetaRawContentBlockDeltaEvent:
			if d, ok := e.Delta.AsAny().(anthropic.BetaTextDelta); ok {
				if thinking {
					fmt.Print("\r\x1b[K" + bold + "claude›" + reset + " ")
					thinking = false
				}
				fmt.Print(d.Text)
				wrote = true
			}
		}
	}
	if thinking {
		fmt.Print("\r\x1b[K" + bold + "claude›" + reset + " ")
	}
	fmt.Println()

	if err := stream.Err(); err != nil {
		c.messages = c.messages[:len(c.messages)-1] // that turn didn't happen
		var apiErr *anthropic.Error
		switch {
		case errors.Is(err, context.Canceled):
			fmt.Println(dim + "(stopped)" + reset)
		case errors.As(err, &apiErr) && apiErr.StatusCode == 401:
			fmt.Fprintln(os.Stderr, "claude-chat: the API key was turned down (401). Check "+keyPath()+".")
		case errors.As(err, &apiErr) && apiErr.StatusCode == 429:
			fmt.Fprintln(os.Stderr, "claude-chat: too many requests just now (429); try again in a moment.")
		case errors.As(err, &apiErr):
			fmt.Fprintf(os.Stderr, "claude-chat: the API said %d: %s\n", apiErr.StatusCode, apiErr.Error())
		default:
			fmt.Fprintln(os.Stderr, "claude-chat: couldn't reach the API:", err)
		}
		return false
	}
	if msg.StopReason == anthropic.BetaStopReasonRefusal {
		c.messages = c.messages[:len(c.messages)-1]
		fmt.Println(dim + "(Claude declined to answer that.)" + reset)
		return false
	}
	// The whole reply goes back next time, thinking blocks included, unchanged.
	c.messages = append(c.messages, msg.ToParam())
	return true
}
