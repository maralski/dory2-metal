def solve(s):
    has_alpha = False
    new_str = list(s)
    for i in range(len(s)):
        if s[i].isalpha():
            has_alpha = True
            new_str[i] = s[i].swapcase()
    result = "".join(new_str)
    if not has_alpha:
        return result[::-1]
    return result


# The task's own tests, added by direct_agent.py
def check(solve):

    # Check some simple cases
    assert solve("AsDf") == "aSdF"
    assert solve("1234") == "4321"
    assert solve("ab") == "AB"
    assert solve("#a@C") == "#A@c"
    assert solve("#AsdfW^45") == "#aSDFw^45"
    assert solve("#6@2") == "2@6#"

    # Check some edge cases that are easy to work out by hand.
    assert solve("#$a^D") == "#$A^d"
    assert solve("#ccc") == "#CCC"

    # Don't remove this line:

check(solve)
