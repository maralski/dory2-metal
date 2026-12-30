def get_max_triples(n):
    c0 = (n + 1) // 3
    c1 = n - c0

    def C(k, r):
        if k < r:
            return 0
        res = 1
        for i in range(r):
            res = res * (k - i) // (i + 1)
        return res

    return C(c0, 3) + C(c1, 3)


# The task's own tests, added by direct_agent.py
def check(get_max_triples):

    assert get_max_triples(5) == 1
    assert get_max_triples(6) == 4
    assert get_max_triples(10) == 36
    assert get_max_triples(100) == 53361

check(get_max_triples)
