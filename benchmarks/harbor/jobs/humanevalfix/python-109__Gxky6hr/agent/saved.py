def move_one_ball(arr):
    if len(arr) == 0:
        return True
    
    sorted_arr = sorted(arr)
    
    # Try removing each element and checking if the rest are sorted
    for i in range(len(arr)):
        candidate = arr[:i] + arr[i+1:]
        if candidate == sorted(candidate):
            return True
    return False

def check(move_one_ball):

    # Check some simple cases
    assert move_one_ball([3, 4, 5, 1, 2]) == True, "This prints if this assert fails 1 (good for debugging!)"
    assert move_one_ball([3, 5, 10, 1, 2]) == True
    assert move_one_ball([4, 3, 1, 2]) == False
    # Check some edge cases that are easy to work out by hand.
    assert move_one_ball([3, 5, 4, 1, 2]) == False, "This prints if this assert fails 2 (also good for debugging!)"
    assert move_one_ball([]) == True

check(move_one_ball)


# The task's own tests, added by direct_agent.py
def check(move_one_ball):

    # Check some simple cases
    assert move_one_ball([3, 4, 5, 1, 2])==True, "This prints if this assert fails 1 (good for debugging!)"
    assert move_one_ball([3, 5, 10, 1, 2])==True
    assert move_one_ball([4, 3, 1, 2])==False
    # Check some edge cases that are easy to work out by hand.
    assert move_one_ball([3, 5, 4, 1, 2])==False, "This prints if this assert fails 2 (also good for debugging!)"
    assert move_one_ball([])==True

check(move_one_ball)
