# .github/scripts/gdb-exception.py - sourced by crash-evidence.sh into gdb
# (gdb -x) on a core: if a thread died in an Objective-C exception, print
# the exception object's name and reason.  Best effort: a core cannot run
# methods, so the strings are read from memory, and anything unreadable is
# reported as such.  Prints nothing when no thread is in an exception.
import gdb

RAISERS = ('-[NSException raise]', 'objc_exception_throw')


def leading_text(data, least=4):
    """The printable ASCII at the start of DATA, if at least LEAST bytes."""
    end = 0
    while end < len(data) and 32 <= data[end] < 127:
        end += 1
    return data[:end].decode() if end >= least else None


def string_at(inferior, address):
    """The text of an NSString at ADDRESS.  GNUstep's string classes (and
    libobjc2's constant strings) keep a pointer to their bytes in one of the
    words after isa; take the first word that points at text."""
    try:
        head = bytes(inferior.read_memory(address, 32))
    except gdb.MemoryError:
        return None
    for offset in range(8, 32, 8):
        word = int.from_bytes(head[offset:offset + 8], 'little')
        if word < 4096:
            continue
        try:
            text = leading_text(bytes(inferior.read_memory(word, 512)))
        except gdb.MemoryError:
            continue
        if text:
            return text
    return None


def exception_object(frame):
    name = frame.name() or ''
    for var in ('self', 'object', 'exception'):
        try:
            value = frame.read_var(var)
            return name, int(value)
        except (ValueError, gdb.error):
            continue
    return name, None


def main():
    inferior = gdb.selected_inferior()
    for thread in inferior.threads():
        thread.switch()
        frame = gdb.newest_frame()
        while frame is not None:
            name = frame.name() or ''
            if any(raiser in name for raiser in RAISERS):
                where, obj = exception_object(frame)
                print('exception: thread %d (%s) in %s' % (thread.num, thread.name or '?', where))
                if obj is None:
                    print('exception: object not readable here (no debug information for %s)' % where)
                    break
                try:
                    words = bytes(inferior.read_memory(obj, 32))
                except gdb.MemoryError:
                    print('exception: object %#x not in the core' % obj)
                    break
                # NSException: isa, then its name and reason strings.
                ename = string_at(inferior, int.from_bytes(words[8:16], 'little'))
                reason = string_at(inferior, int.from_bytes(words[16:24], 'little'))
                print('exception: name %s' % (ename or '(unreadable)'))
                print('exception: reason %s' % (reason or '(unreadable)'))
                break
            frame = frame.older()


try:
    main()
except gdb.error as error:
    print('exception: not read (%s)' % error)
