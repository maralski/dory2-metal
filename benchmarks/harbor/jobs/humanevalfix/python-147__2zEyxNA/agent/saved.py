def get_max_triples(n):
    c0 = n // 3
    non_multiples = n - c0
    total = (c0 * (c0 - 1) * (c0 - 2) // 6) + (non_multiples * (non_multiples - 1) * (non_multiples - 2) // 6)
    return total


# The task's own tests, added by direct_agent.py
def check(get_max_triples):

    assert get_max_triples(5) == 1
    assert get_max_triples(6) == 4
    assert get_max_triples(10) == 36
    assert get_max_triples(100) == 53361

check(get_max_triples)
