# Murmur vs Wispr Flow, side by side

Two parts. Part one takes about fifteen minutes. Part two is a week of normal use.

## Before you start

- Murmur listens on Right Option, or on a mouse side button when `hotkey` is
  `mouse`. Check which trigger Wispr Flow uses. If it is the same one, change
  one of them for the test, or both apps will fire together.
- Turn on Murmur's cleanup pass so the comparison is fair. Menu, **Set API Key…**
  or tick **Use Anthropic CLI Sign-In**. The menu should read "AI cleanup: on".
- Open an empty note in any text editor. Dictate each line into Murmur, press
  Return, then dictate the same line into Wispr Flow.
- Say each line the way you would to a person. Leave the stumbles in where the
  line has them written.
- On three or four of the longer lines, stop for a second in the middle of a
  sentence, the way you do when you are thinking. Stray full stops show up
  there first.

## Part one: twenty lines

Mark each result: **OK** if you would send it as is, **fix** if you had to touch
it, and note what was wrong. Mark speed as fast, fine or slow.

| # | Say this | Murmur | Wispr Flow |
|---|---|---|---|
| 1 | Send it. | | |
| 2 | Can you send me the invoice by Friday? | | |
| 3 | I'll be there at three forty five, maybe four. | | |
| 4 | The total came to one thousand two hundred fifty dollars and thirty cents. | | |
| 5 | Call me at seven oh four, five five five, zero one four two. | | |
| 6 | Let's meet Tuesday, no wait, Thursday at ten. | | |
| 7 | Make the button blue, actually make it green, and move it to the right. | | |
| 8 | Um, so, I think we should, uh, push the launch to next week. | | |
| 9 | Three things: first the contract, second the deposit, third the kickoff call. | | |
| 10 | Open the config dot json file and change the port to eight thousand eighty. | | |
| 11 | Push the fix to GitHub and redeploy the Next.js app on Vercel. | | |
| 12 | The API returned a four oh four on the webhook endpoint. | | |
| 13 | Dear Sam, new paragraph, thanks for the quick turnaround, new paragraph, are you free Monday, question mark | | |
| 14 | I don't think that's right, is it? | | |
| 15 | She said, quote, we'll sign tomorrow, end quote. | | |
| 16 | (whisper this one) Remind me to call the bank in the morning. | | |
| 17 | (say this fast, in one breath) We need to finalize the scope, send the proposal, schedule the walkthrough and confirm the budget before the end of the month. | | |
| 18 | (pause for three full seconds in the middle) I wanted to ask about ... the timeline for phase two. | | |
| 19 | (your own line with a client or product name) | | |
| 20 | (your own line with a person's name and a street address) | | |

Then one long one. Talk for a full minute about what you did today, without
stopping, into each app.

| | Murmur | Wispr Flow |
|---|---|---|
| Seconds from letting go to text | | |
| Words wrong or missing | | |
| Would you send it as is? | | |

## Part two: a week of normal use

Use Murmur as the default. Switch to Wispr Flow only when Murmur lets you down,
and write down each time.

| Day | Dictations | Had to fix | Switched to Wispr | Why |
|---|---|---|---|---|
| 1 | | | | |
| 2 | | | | |
| 3 | | | | |
| 4 | | | | |
| 5 | | | | |
| 6 | | | | |
| 7 | | | | |

Three things worth watching for, because they were the weak spots before this
version:

1. **The first dictation after a long break.** Before, three in ten took over
   three seconds once Murmur had sat idle for half an hour. The log shows what
   happened each time. Look for `warm-up` and `model ready` lines in
   `~/.murmur/murmur.log`.
2. **Names.** Anything Murmur gets wrong twice belongs in `vocabularyPrompt` in
   the config. That one field does most of the work.
3. **Apps where the paste fails.** Note the app. Those are fixable one at a time.

## What would count as competitive

- Part one: Murmur is OK on at least as many lines as Wispr Flow, give or take two.
- Part two: you reach for Wispr Flow less than once a day by the end of the week.
