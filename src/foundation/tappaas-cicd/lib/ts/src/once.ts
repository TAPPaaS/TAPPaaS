// once.ts — a value shown once (a password link): a verb prints it on a line of
// its own that starts with ONCE_PREFIX. On a terminal that is the value, for
// whoever ran the verb. The console's jobs keep such a line in memory only,
// never in the job's output, Activity or a log, and give it once to the person
// who ran the job (ui/src/jobs.ts takeOnce).

export const ONCE_PREFIX = "one-time value: ";

/** The line that prints a value once. */
export const onceLine = (value: string): string => `${ONCE_PREFIX}${value}`;
