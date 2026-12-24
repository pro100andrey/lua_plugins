/* What the worker does to itself before it runs the code of a plugin. */
#ifndef CONFINE_H
#define CONFINE_H

/*
 * Leaves the process its memory, the time, and stdin, stdout and stderr: no
 * files, no network, no programs, and nothing else that the host had open.
 * Cannot be undone. Returns 0 if the system has no such sandbox.
 */
int confine(void);

/* Why it has none, where that is known; else an empty text. */
const char *why_not_confined(void);

/* Kills the process after so many seconds, even if it is stuck and the host is
   gone. 0 calls that off. */
void set_alarm(int seconds);

#endif
